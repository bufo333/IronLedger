//! HQ operations (Stage 9C, ARCH §9.4): mek bays as occupied slots with
//! queues, construction/upgrade projects, and component fabrication. The
//! back office sets the pace: command admins shorten paperwork, and the
//! whole staff must be there for facilities to run at built level. It also
//! owns the back-office staff counts (`hqStaff`), the staffing refresh, and
//! autostaffing.
//! No MekHQ counterpart: the HQ network is this game's extension
//! (docs/mekhq-map.md).

const artillery = @import("artillery.zig");
const std = @import("std");
const artillery_service = @import("artillery_service.zig");
const maintenance = @import("maintenance.zig");
const rng_mod = @import("rng.zig");
const tuning = @import("../domain/tuning.zig").t;
const types = @import("../domain/types.zig");
const hq_mod = @import("../domain/hq.zig");
const part_mod = @import("../domain/part.zig");
const unit_mod = @import("../domain/unit.zig");
const person_mod = @import("../domain/person.zig");
const sites = @import("sites.zig");
const toe = @import("toe.zig");
const commander_mod = @import("../domain/commander.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;
const founding = @import("founding.zig");
const posture = @import("posture.zig");
const refit_m = @import("refit.zig");
const planet_mod = @import("../domain/planet.zig");
const market_mod = @import("../econ/market.zig");
const treasury = @import("treasury.zig");
const network = @import("network.zig");
const lift_mod = @import("lift.zig");
const commands = @import("commands.zig");
const medical = @import("medical.zig");
const rivals = @import("rivals.zig");

// ----------------------------------------------------- the back office

/// `count` is how many admins of the role are posted; `best_skill` is the
/// lowest, i.e. best, admin skill among them (rule 60), staying at its
/// default of 7 when `count` is zero — no admin posted.
pub const StaffSummary = struct { count: u32 = 0, best_skill: u8 = 7 };

/// Reads the current postings at `hq_id` into a `StaffSummary` for `role`:
/// the active people of the HQ's own outfit posted there (ARCHITECTURE.md
/// §5 "Ownership"). An unknown HQ has none.
pub fn hqStaff(gs: *const GameState, hq_id: types.HqId, role: person_mod.Role) StaffSummary {
    var s: StaffSummary = .{};
    const hq = gs.hqs.getPtr(hq_id) orelse return s;
    for (gs.people.values()) |*p| {
        if (!postedTo(p, hq) or p.role != role) continue;
        s.count += 1;
        s.best_skill = @min(s.best_skill, p.skill(.admin) orelse 7);
    }
    return s;
}

/// Whether `p` counts toward `hq`'s staff: active, posted there, and of the
/// HQ's own outfit. A person of another outfit posted there counts for no
/// HQ, even when a corrupt save holds one before validation refuses it.
fn postedTo(p: *const person_mod.Person, hq: *const hq_mod.Hq) bool {
    return p.status == .active and p.posted_hq == hq.id and std.meta.eql(p.outfit, hq.outfit);
}

/// Recompute every HQ's `staff_assigned` from real postings (derived
/// state, rebuilt after every posting change and on load): the active
/// people of the HQ's own outfit posted there, so a merc company's base HQ
/// is staffed by its own admins (docs/p5d-conflict-world-design.md R6b-D2).
pub fn refreshHqStaffing(gs: *GameState) void {
    for (gs.hqs.values()) |*h| h.staff_assigned = 0;
    for (gs.people.values()) |*p| {
        if (p.posted_hq == .none) continue;
        const h = gs.hqs.getPtr(p.posted_hq) orelse continue;
        if (postedTo(p, h)) h.staff_assigned += 1;
    }
}

/// Recruit and post admins until an HQ meets its staffing requirement (the
/// convenience path; the hiring hall is the considered one). Returns how
/// many were hired.
pub fn staffHqToRequirement(gs: *GameState, hq_id: types.HqId) !u32 {
    const hq = gs.hqs.getPtr(hq_id) orelse return error.UnknownHq;
    const req = hq.staffRequired();
    var hired: u32 = 0;
    for (req.hiringPlan()) |entry| {
        const have = hqStaff(gs, hq_id, entry.role).count;
        var n: u32 = entry.need -| have;
        while (n > 0) : (n -= 1) {
            const pid = try @import("personnel.zig").recruitGenerated(gs, entry.role, hq_id, .market);
            gs.person(pid).?.posted_hq = hq_id;
            hired += 1;
        }
    }
    refreshHqStaffing(gs);
    return hired;
}

/// Work slots a mek bay grants.
pub fn baySlots(gs: *GameState, hq_id: types.HqId) u32 {
    const hq = gs.hqs.getPtr(hq_id) orelse return 0;
    return @as(u32, hq.effectiveFacilityLevel(.mek_bay)) * tuning.hq_ops.slots_per_bay_level;
}

/// A bay's occupancy: jobs on the bench and jobs waiting for a slot. The
/// desk, the HQ screen, the Lab and the checklist print this one count.
pub const BayLoad = struct { busy: u32, queued: u32 };

pub fn bayLoad(gs: *GameState, hq_id: types.HqId) BayLoad {
    var load: BayLoad = .{ .busy = 0, .queued = 0 };
    for (gs.bay_jobs.items) |j| {
        if (j.hq != hq_id) continue;
        if (j.started_day != null) load.busy += 1 else load.queued += 1;
    }
    return load;
}

pub fn activeJobs(gs: *GameState, hq_id: types.HqId) u32 {
    return bayLoad(gs, hq_id).busy;
}

/// Units of a part already bound for an HQ's shelf: orders in flight to
/// it plus fabrication jobs in its bay, queued or started (a job leaves the
/// bay the day its part lands). Reorder points, the demand ledger and the
/// keep-stocked pane all count "coming" this way.
pub fn comingToHq(gs: *GameState, hq_id: types.HqId, key: []const u8) u32 {
    var coming: u32 = 0;
    for (gs.part_orders.items) |o| if (std.mem.eql(u8, o.part_key, key) and o.dest == .hq and o.dest.hq == hq_id and o.inFlight()) {
        coming += o.quantity;
    };
    for (gs.bay_jobs.items) |j| if (j.hq == hq_id and j.kind == .fabrication and std.mem.eql(u8, j.item_key, key)) {
        coming += 1;
    };
    return coming;
}

/// State of an HQ keep-stocked line: what the Market screen shows and
/// what the stock-policy tick uses for its skip decision.  One rule for
/// both consumers (rule 20): the screen never says "reorders tomorrow"
/// when the tick would skip the line.  Pure: no mutation, no RNG (C11k).
pub const ReorderState = enum {
    stocked, // have >= min; nothing to do
    coming, // orders or fab jobs already bound for this shelf
    waiting, // nothing coming, but a failed order within 7 days
    reorders, // will place a new order or fab job next tick
};

/// Reorder state for one keep-stocked line.  Pure: no mutation, no RNG.
/// `today` is `gs.clock.day_index`. A failed order of the line's key to any
/// of the player's sites within 7 days makes it wait; a merc company's
/// failed order never does (docs/p5d-conflict-world-design.md R9-D4).
pub fn stockLineState(gs: *GameState, sp: state_mod.StockPolicy, today: u32) ReorderState {
    const have = gs.stockCount(.{ .hq = sp.hq }, sp.part_key);
    if (have >= sp.min) return .stocked;
    if (comingToHq(gs, sp.hq, sp.part_key) > 0) return .coming;
    for (gs.part_orders.items) |o| {
        if (gs.siteOutfit(o.dest) != .player) continue;
        if (std.mem.eql(u8, o.part_key, sp.part_key) and o.status == .failed and o.ordered_day + 7 > today) return .waiting;
    }
    return .reorders;
}

pub fn hasJobForUnit(gs: *GameState, unit_id: types.UnitId) bool {
    for (gs.bay_jobs.items) |j| {
        if (j.unit == unit_id) return true;
    }
    return false;
}

/// Paperwork lead time at this HQ: command admins push permits through.
pub fn paperworkDaysFor(gs: *GameState, hq_id: types.HqId) u32 {
    const cmd = hqStaff(gs, hq_id, .admin_command);
    return hq_mod.paperworkDays(@min(cmd.count, 5));
}

pub const QueueError = error{ UnknownUnit, NoHq, NoBay, MissingComponents, WrittenOff } || std.mem.Allocator.Error;

// ---- the one rule for structural needs ----
//
// "Which components does this hull need, and where" is answered once,
// here: the depot queue, the Market DEMAND pane, the Forces DAMAGE pane,
// the unassigned pool and the REPL `demand` verb all call it, so the depot
// never refuses a wreck for a part the screens say is on hand (rule 20).

/// One structural component the depot consumes rebuilding a hull: the slot
/// it restores and the comp_* key for the hull's weight class.
pub const DepotNeed = struct { slot_key: []const u8, component: []const u8 };

/// What the depot takes from the hull's home warehouse when its job is
/// queued: one component per destroyed or missing structure slot. Damaged
/// structure is bay time alone; a scrap wreck cannot be rebuilt and needs
/// nothing; every other wreck is counted like any hull. Empty for whole hulls.
pub fn depotNeeds(alloc: std.mem.Allocator, u: *const unit_mod.Unit) ![]DepotNeed {
    var buf: [max_depot_needs]DepotNeed = undefined;
    return alloc.dupe(DepotNeed, depotNeedsBuf(u, &buf));
}

/// A hull has at most eight structure locations (head, three torsos, four limbs).
pub const max_depot_needs = 8;

/// `depotNeeds` without an allocator: the needs land in `buf`.
pub fn depotNeedsBuf(u: *const unit_mod.Unit, buf: []DepotNeed) []DepotNeed {
    var n: usize = 0;
    if (u.wreck == .scrap) return buf[0..0];
    for (u.slots.items) |s| {
        if (!slotNeedsComponent(s) or n == buf.len) continue;
        buf[n] = .{ .slot_key = s.slot_key, .component = part_mod.componentFor(s.slot_key, u.chassis_key) };
        n += 1;
    }
    return buf[0..n];
}

/// The slot-level half of `depotNeeds`, for callers walking a hull's slots.
pub fn slotNeedsComponent(s: unit_mod.PartSlot) bool {
    return s.class == .structure and (s.condition == .destroyed or s.condition == .missing);
}

/// The HQ that hosts a new company: `preferred` when
/// it has a free combat-company slot, else the first HQ that has one,
/// else `.none`. `new_company` and the Forces screen's + share it.
pub fn hqWithCompanySlot(gs: *GameState, preferred: types.HqId) types.HqId {
    if (gs.hqs.getPtr(preferred)) |h| if (h.ownedByPlayer() and toe.companiesAtHq(gs, preferred) < h.capacity().combat_companies) return preferred;
    var hit = gs.hqs.iterator();
    while (hit.next()) |e| if (e.value_ptr.ownedByPlayer() and toe.companiesAtHq(gs, e.value_ptr.id) < e.value_ptr.capacity().combat_companies) return e.value_ptr.id;
    return .none;
}

/// Where a hull's components must sit for the depot to use them: its own
/// home HQ, the seat for the unassigned pool.
pub fn depotHqFor(gs: *GameState, u: *const unit_mod.Unit) types.HqId {
    return gs.homeHqFor(u.force);
}

/// The first component `depotNeeds` lists that the hull's home warehouse
/// lacks, or null when the depot could start today. Counts per key, so two
/// torsos want two assemblies.
pub fn depotShortfall(gs: *GameState, u: *const unit_mod.Unit) ?[]const u8 {
    const hq_id = depotHqFor(gs, u);
    var buf: [max_depot_needs]DepotNeed = undefined;
    const needs = depotNeedsBuf(u, &buf);
    for (needs, 0..) |n, i| {
        var wanted: u32 = 0;
        for (needs[0 .. i + 1]) |m| if (std.mem.eql(u8, m.component, n.component)) {
            wanted += 1;
        };
        if (gs.stockCount(.{ .hq = hq_id }, n.component) < wanted) return n.component;
    }
    return null;
}

// ---- the one rule for field spares ----
//
// Field work (armor, weapons, equipment, ammo) is done where the hull sits
// by its own tech from that site's shelf: the weekly repair pass takes
// the part there, `replace` orders it there, and every screen's "need /
// on hand / coming / short" for gear reads this ledger for that site.

/// A field-work mount that wants a spare: destroyed or missing (a damaged
/// one is hours alone).
pub fn slotNeedsSpare(s: unit_mod.PartSlot) bool {
    if (s.condition != .destroyed and s.condition != .missing) return false;
    return unit_mod.repairTier(s.class, s.condition) == .field;
}

/// Where a hull's field work happens and its spares must sit.
pub fn spareSiteFor(gs: *GameState, u: *const unit_mod.Unit) types.Site {
    return sites.siteForForce(gs, u.force);
}

/// Units of a part already ordered to a site and still on the way.
pub fn comingToSite(gs: *GameState, site: types.Site, key: []const u8) u32 {
    var coming: u32 = 0;
    for (gs.part_orders.items) |o| if (std.mem.eql(u8, o.part_key, key) and o.inFlight() and std.meta.eql(o.dest, site)) {
        coming += o.quantity;
    };
    return coming;
}

/// The spares ledger for one site: every hull of the site's own outfit
/// (`GameState.siteOutfit`) whose field work happens there (scrap
/// excepted), aggregated by part key in first-seen order, against the
/// site's shelf and the orders bound for it. A player site's ledger lists
/// the player's hulls; a merc company's base lists its company's, which its
/// weekly parts pass buys for (`rivals.mercCompanyPartsPass`;
/// docs/p5d-conflict-world-design.md R9b).
pub fn spareDemand(alloc: std.mem.Allocator, gs: *GameState, site: types.Site) ![]ComponentLine {
    const outfit = gs.siteOutfit(site);
    var need: std.StringArrayHashMapUnmanaged(u32) = .empty;
    var uit = gs.units.iterator();
    while (uit.next()) |e| {
        const u = e.value_ptr;
        if (!std.meta.eql(u.outfit, outfit) or u.wreck == .scrap or !std.meta.eql(spareSiteFor(gs, u), site)) continue;
        for (u.slots.items) |s| {
            if (!slotNeedsSpare(s)) continue;
            const g = try need.getOrPut(alloc, s.part_key);
            if (!g.found_existing) g.value_ptr.* = 0;
            g.value_ptr.* += 1;
        }
    }
    try artillery_service.addRepairDemand(alloc, gs, site, null, false, &need);
    var out: std.ArrayListUnmanaged(ComponentLine) = .empty;
    var it = need.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const n = e.value_ptr.*;
        const on_hand = gs.stockCount(site, key);
        const coming = comingToSite(gs, site, key);
        try out.append(alloc, .{ .key = key, .need = n, .on_hand = on_hand, .coming = coming, .short = n -| (on_hand + coming) });
    }
    return out.toOwnedSlice(alloc);
}

/// The sites whose gear an HQ's Market screen answers for: the HQ's own
/// shelf, then the field stores of every company homed there that is away.
pub fn spareSitesOf(alloc: std.mem.Allocator, gs: *GameState, hq_id: types.HqId) ![]types.Site {
    var out: std.ArrayListUnmanaged(types.Site) = .empty;
    try out.append(alloc, .{ .hq = hq_id });
    var fit = gs.forces.iterator();
    while (fit.next()) |e| {
        const f = e.value_ptr;
        if (!f.ownedByPlayer() or f.echelon != .company or gs.homeHqFor(f.id) != hq_id or posture.isCompanyHome(gs, f.id)) continue;
        try out.append(alloc, .{ .company = f.id });
    }
    return out.toOwnedSlice(alloc);
}

/// One line of the components ledger: what the hulls homed at an HQ need,
/// what its shelf holds, what is ordered or being fabricated for it, and
/// the gap the player has to close.
pub const ComponentLine = struct {
    key: []const u8,
    need: u32,
    on_hand: u32,
    coming: u32,
    short: u32,
};

/// The components ledger for one HQ's depot: every hull of the HQ's own
/// outfit whose home HQ it is (one company when `company` is given; the
/// player's hulls for an HQ that names nothing), aggregated by component key
/// in first-seen order. A hull already in the bay has had its parts taken,
/// so it is not demand. `coming` counts part orders bound for the HQ and
/// fabrication jobs in its bay. Every screen that prints a structural
/// shortfall prints these lines, and a merc company's fabrication reads its
/// base's (docs/p5d-conflict-world-design.md R8-D2).
pub fn componentDemand(alloc: std.mem.Allocator, gs: *GameState, hq_id: types.HqId, company: ?types.ForceId) ![]ComponentLine {
    const outfit = gs.hqOutfit(hq_id);
    var need: std.StringArrayHashMapUnmanaged(u32) = .empty;
    var uit = gs.units.iterator();
    while (uit.next()) |e| {
        const u = e.value_ptr;
        if (!std.meta.eql(u.outfit, outfit) or depotHqFor(gs, u) != hq_id or hasJobForUnit(gs, u.id)) continue;
        if (company) |c| if (gs.companyOf(u.force) != c) continue;
        for (try depotNeeds(alloc, u)) |n| {
            const g = try need.getOrPut(alloc, n.component);
            if (!g.found_existing) g.value_ptr.* = 0;
            g.value_ptr.* += 1;
        }
    }
    try artillery_service.addRepairDemand(alloc, gs, .{ .hq = hq_id }, company, true, &need);
    var out: std.ArrayListUnmanaged(ComponentLine) = .empty;
    var it = need.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const n = e.value_ptr.*;
        const on_hand = gs.stockCount(.{ .hq = hq_id }, key);
        const coming = comingToHq(gs, hq_id, key);
        try out.append(alloc, .{ .key = key, .need = n, .on_hand = on_hand, .coming = coming, .short = n -| (on_hand + coming) });
    }
    return out.toOwnedSlice(alloc);
}

/// The new engine a rebuild needs: TechManual price for the
/// design, zero unless the hull died of an engine kill or a cook-off.
pub fn engineCharge(u: *const unit_mod.Unit) types.CBills {
    if (!u.wreck.needsEngine()) return 0;
    const design = @import("../domain/chassis.zig").find(u.chassis_key) orelse return 0;
    return unit_mod.engineCost(design.tonnage, design.walk_mp);
}

/// What `outfit`'s bay charges to fabricate `quantity` of component `key`
/// (ARCHITECTURE.md §9.8's structural-parts guarantee): the catalog cost at
/// `market.structural_fab_cost_mult_bp`, then the difficulty's `fab_cost_bp`
/// for the player only; a merc company pays the full rate with no
/// difficulty scaling (docs/p5d-conflict-world-design.md R8-D1). Null for a
/// key the catalog lacks. `fabricate` charges it and `rebuildEstimate`
/// prices every component with it. Pure.
pub fn fabricationCost(gs: *const GameState, outfit: types.Outfit, key: []const u8, quantity: u32) ?types.CBills {
    const def = part_mod.find(key) orelse return null;
    const fabricated = types.applyBp(def.cost * quantity, market_mod.structural_fab_cost_mult_bp);
    return if (outfit == .player) types.applyBp(fabricated, gs.diff().fab_cost_bp) else fabricated;
}

/// What bringing this hull back would cost its outfit at today's prices:
/// every destroyed or missing component fabricated (`fabricationCost`), the
/// depot labour, and the engine. Null for scrap. The hangar sets it against
/// a new hull, and a merc company's write-off reads it
/// (`beyondEconomicalRepair`).
pub fn rebuildEstimate(gs: *GameState, u: *const unit_mod.Unit) ?types.CBills {
    if (u.wreck == .scrap) return null;
    var total: types.CBills = 0;
    var needed: i64 = 0; // every structure hit is bay labour, damaged ones included
    for (u.slots.items) |s| {
        if (s.class == .structure and s.condition != .ok) needed += 1;
    }
    var buf: [max_depot_needs]DepotNeed = undefined;
    for (depotNeedsBuf(u, &buf)) |n| total += fabricationCost(gs, u.outfit, n.component, 1) orelse continue;
    total += @divTrunc(u.purchase_price, tuning.hq_ops.depot_labour_divisor) * needed;
    return total + engineCharge(u);
}

/// True when a rebuild costs more than `writeoff_bp` of a new hull.
pub fn beyondEconomicalRepair(gs: *GameState, u: *const unit_mod.Unit) bool {
    if (u.status != .destroyed) return false;
    const est = rebuildEstimate(gs, u) orelse return true;
    const design = @import("../domain/chassis.zig").find(u.chassis_key) orelse return false;
    return est > types.applyBp(design.cost, tuning.loss.writeoff_bp);
}

/// Queue a depot repair: takes the needed structural components from the
/// HQ's warehouse up front (false = something's missing; see `demand`).
/// Every outfit's hull is queued by this one rule at its own home HQ: a
/// merc company's at its base (docs/p5d-conflict-world-design.md R8). Only
/// the player's hull gets a maintenance-log entry (R8-D5). `NoHq` while the
/// hull's outfit holds no HQ.
pub fn queueDepotRepair(gs: *GameState, unit_id: types.UnitId) QueueError!bool {
    const u = gs.unit(unit_id) orelse return error.UnknownUnit;
    if (gs.seatOf(u.outfit) == .none) return error.NoHq;
    // The hull's own home HQ (its company's supplying HQ) does
    // the work and supplies the components — not the outfit's first HQ.
    const hq_id = gs.homeHqFor(u.force);
    const hq = gs.hqs.getPtr(hq_id) orelse return error.NoHq;
    if (!hq.supportsStructuralRepair()) return error.NoBay;
    if (hasJobForUnit(gs, unit_id)) return true;
    if (u.wreck == .scrap) return error.WrittenOff; // strip it
    // A destroyed hull with every structure slot intact is cored here, so
    // the rebuild needs its component like any other wreck. The coring
    // below is provisional: a refusal in the component check that follows
    // restores it, so an expected refusal leaves the hull untouched (13).
    var needs_coring = false;
    if (u.status == .destroyed) {
        var any = false;
        for (u.slots.items) |s| if (s.class == .structure and s.condition != .ok) {
            any = true;
        };
        needs_coring = !any;
    }
    // Reserve bay-job capacity before any mutation (rule 12): the append
    // after the takeStock loop must not fail with the hull already cored
    // or stock already consumed.
    try gs.bay_jobs.ensureUnusedCapacity(gs.allocator(), 1);
    const u_logs = u.ownedByPlayer() and u.hull_instance_id != .none;
    if (u_logs) try gs.maintenance_entries.ensureUnusedCapacity(gs.allocator(), 1);
    const prev_wreck = u.wreck;
    if (needs_coring) u.markWrecked();

    if (!u.needsDepot()) return true; // whole: nothing to queue
    // Bay time scales with every structure hit, damaged ones included.
    var needed: u32 = 0;
    for (u.slots.items) |s| {
        if (s.class == .structure and s.condition != .ok) needed += 1;
    }
    // Every component present before any is consumed (`depotShortfall` is
    // the same check the screens print).
    if (depotShortfall(gs, u) != null) {
        if (needs_coring) uncore(u, prev_wreck);
        return false;
    }
    var buf: [max_depot_needs]DepotNeed = undefined;
    for (depotNeedsBuf(u, &buf)) |n| {
        if (!gs.takeStock(.{ .hq = hq_id }, n.component, 1)) {
            if (needs_coring) uncore(u, prev_wreck);
            return false;
        }
    }

    const depot_cost = @divTrunc(u.purchase_price, tuning.hq_ops.depot_labour_divisor) * needed + engineCharge(u);
    gs.bay_jobs.appendAssumeCapacity(.{
        .hq = hq_id,
        .kind = .depot_repair,
        .unit = unit_id,
        .duration_days = tuning.hq_ops.depot_base_days + tuning.hq_ops.depot_days_per_component * needed + (if (u.wreck.needsEngine()) tuning.loss.engine_rebuild_days else 0),
        .queued_day = gs.clock.day_index,
        .cost = depot_cost,
    });
    if (u_logs) gs.appendMaintenanceEntry(u, .repair, depot_cost);
    return true;
}

/// Undo `queueDepotRepair`'s provisional coring: a hull that needed coring
/// had every structure slot intact beforehand, so restoring the wreck
/// cause and putting that one slot back to `.ok` is exact, not a guess.
fn uncore(u: *unit_mod.Unit, prev_wreck: unit_mod.WreckCause) void {
    u.wreck = prev_wreck;
    for (u.slots.items) |*s| if (s.class == .structure and s.condition != .ok) {
        s.condition = .ok;
    };
}

pub fn queueReactivation(gs: *GameState, unit_id: types.UnitId) QueueError!void {
    const u = gs.unit(unit_id) orelse return error.UnknownUnit;
    if (gs.seat() == .none) return error.NoHq;
    const hq_id = gs.homeHqFor(u.force); // its own home HQ's bay, as for depot work
    if (baySlots(gs, hq_id) == 0) return error.NoBay;
    try gs.bay_jobs.append(gs.allocator(), .{
        .hq = hq_id,
        .kind = .reactivation,
        .unit = unit_id,
        .duration_days = unit_mod.reactivationDays(u.quality),
        .queued_day = gs.clock.day_index,
        .cost = @divTrunc(u.purchase_price, 100),
    });
}

/// Can this HQ's bay fabricate this component? A bay at all, at
/// the level the assembly's class needs (heavy 2, assault 3), and for
/// assault assemblies a regional or brigade HQ.
pub fn canFabricate(gs: *GameState, hq_id: types.HqId, key: []const u8) bool {
    const def = part_mod.find(key) orelse return false;
    if (!part_mod.isComponent(key) or baySlots(gs, hq_id) == 0) return false;
    const hq = gs.hqs.getPtr(hq_id) orelse return false;
    if (hq.effectiveFacilityLevel(.mek_bay) < def.fab_min_bay) return false;
    if (def.fab_regional and hq.tier == .field) return false;
    return true;
}

/// Can this HQ rebuild the structure of this design? Its bay must be rated
/// for the design's weight-class assemblies — the centre torso is the
/// test, vehicles included. A design with no chassis entry rates medium.
pub fn bayCanRebuild(gs: *GameState, hq_id: types.HqId, chassis_key: []const u8) bool {
    return canFabricate(gs, hq_id, part_mod.componentFor("ct.structure", chassis_key));
}

/// "needs a level-2 bay to rebuild" / "needs a level-3 bay at a regional
/// HQ to rebuild" for a design's assemblies, or "" when the lightest bay
/// will do.
pub fn rebuildNeed(chassis_key: []const u8) []const u8 {
    const def = part_mod.find(part_mod.componentFor("ct.structure", chassis_key)) orelse return "";
    if (def.fab_regional) return "needs a level-3 bay at a regional HQ to rebuild";
    if (def.fab_min_bay >= 2) return "needs a level-2 bay to rebuild";
    return "";
}

/// Fabricate components in the bay: the §9.8 guarantee — always available,
/// at a premium, over bay time — for what the bay is rated to build.
/// Cost is paid by the caller up front.
pub fn queueFabrication(gs: *GameState, hq_id: types.HqId, key: []const u8, quantity: u32) QueueError!void {
    if (baySlots(gs, hq_id) == 0) return error.NoBay;
    for (0..quantity) |_| {
        try gs.bay_jobs.append(gs.allocator(), .{
            .hq = hq_id,
            .kind = .fabrication,
            .item_key = key,
            .duration_days = part_mod.fabricationDays(key),
            .queued_day = gs.clock.day_index,
        });
    }
}

/// Why a facility cannot be upgraded right now: the command refuses on it
/// before a C-bill moves, the HQ screen dims on it.
pub const UpgradeBlock = enum { in_progress, maxed, funds_short };

pub fn upgradeBlock(gs: *GameState, hq_id: types.HqId, kind: hq_mod.FacilityKind) ?UpgradeBlock {
    const hq = gs.hqs.getPtr(hq_id) orelse return .maxed;
    for (hq.projects.items) |p| {
        if (p.facility == kind and p.phase(gs.clock.day_index) != .complete) return .in_progress;
    }
    const to_level = hq.facilityLevel(kind) + 1;
    if (to_level > hq_mod.max_facility_level) return .maxed;
    if (hq.funds < hq_mod.upgradeCost(kind, to_level)) return .funds_short;
    return null;
}

/// Start (or level up) a facility as a construction project.
pub fn startUpgrade(gs: *GameState, hq_id: types.HqId, kind: hq_mod.FacilityKind) !void {
    const hq = gs.hqs.getPtr(hq_id) orelse return error.UnknownHq;
    for (hq.projects.items) |p| {
        if (p.facility == kind and p.phase(gs.clock.day_index) != .complete) return error.ProjectInProgress;
    }
    const to_level = hq.facilityLevel(kind) + 1;
    if (to_level > hq_mod.max_facility_level) return error.MaxLevel;
    const paperwork = paperworkDaysFor(gs, hq_id);
    const build_days: u32 = tuning.hq_ops.build_days_per_level * @as(u32, to_level);
    try hq.projects.append(gs.allocator(), .{
        .kind = .facility_upgrade,
        .facility = kind,
        .target_level = to_level,
        .started_day = gs.clock.day_index,
        .paperwork_done_day = gs.clock.day_index + paperwork,
        .construction_done_day = gs.clock.day_index + paperwork + build_days,
        .cost = hq_mod.upgradeCost(kind, to_level),
    });
    try gs.log(.construction, .{ .hq = hq_id }, "[construction] {s} → level {d}: {d} days paperwork, {d} days build", .{
        @tagName(kind), to_level, paperwork, build_days,
    });
}

pub const tier_upgrade_cost: types.CBills = tuning.hq_ops.tier_upgrade_cost;
pub const tier_upgrade_build_days: u32 = tuning.hq_ops.tier_upgrade_build_days;

/// Field → regional: the beachhead becomes a ring. A project with
/// paperwork then a long build; on completion the HQ gains the regional
/// facility set and starts projecting influence.
pub fn startTierUpgrade(gs: *GameState, hq_id: types.HqId) !void {
    const hq = gs.hqs.getPtr(hq_id) orelse return error.UnknownHq;
    if (hq.tier != .field) return error.MaxLevel;
    for (hq.projects.items) |p| {
        if (p.kind == .tier_upgrade) return error.ProjectInProgress;
    }
    const paperwork = paperworkDaysFor(gs, hq_id);
    try hq.projects.ensureUnusedCapacity(gs.allocator(), 1);
    var date_buf: [10]u8 = undefined;
    const line = try std.fmt.allocPrint(
        gs.allocator(),
        "{s} [construction] {s} → regional HQ: {d} days paperwork, {d} days build",
        .{ gs.clock.date.text(&date_buf), hq.name, paperwork, tier_upgrade_build_days },
    );
    try gs.reserveLog(1);
    // ---- commit: no fallible operation past this point ----
    hq.projects.appendAssumeCapacity(.{
        .kind = .tier_upgrade,
        .started_day = gs.clock.day_index,
        .paperwork_done_day = gs.clock.day_index + paperwork,
        .construction_done_day = gs.clock.day_index + paperwork + tier_upgrade_build_days,
        .cost = tier_upgrade_cost,
    });
    gs.event_log.appendAssumeCapacity(.{
        .day = gs.clock.day_index,
        .category = .construction,
        .hq = hq_id,
        .text = line,
    });
}

// ------------------------------------------------- repair outcomes

pub const RepairOdds = struct {
    skill: u8,
    target: i32,
    clean_pct: u8,
    fault_pct: u8,
    redo_pct: u8,
    tech: types.PersonId,
};

/// The best mek tech who could take the job: the hull's own tech, else
/// the sharpest available one of the HQ's own outfit (the hull's for an HQ
/// that names nothing) on the books at home.
fn bestTechFor(gs: *GameState, hq_id: types.HqId, u: *const unit_mod.Unit) ?*person_mod.Person {
    if (gs.person(u.tech)) |t| if (t.isAvailable(gs.clock.day_index)) return t;
    const role: person_mod.Role = unit_mod.techRoleFor(u.kind) orelse .tech_mek;
    const outfit: types.Outfit = if (gs.hqs.getPtr(hq_id)) |h| h.outfit else u.outfit;
    var best: ?*person_mod.Person = null;
    var it = gs.people.iterator();
    while (it.next()) |e| {
        const p = e.value_ptr;
        if (!std.meta.eql(p.outfit, outfit) or p.role != role or !p.isAvailable(gs.clock.day_index)) continue;
        const home = if (p.assigned_force != .none) gs.homeHqFor(p.assigned_force) else hq_id;
        if (home != hq_id) continue;
        const sk = p.skill(role.primarySkill()) orelse 7;
        if (best == null or sk < (best.?.skill(role.primarySkill()) orelse 7)) best = p;
    }
    return best;
}

/// What a depot repair or refit on this hull is likely to come to.
pub fn repairOdds(gs: *GameState, hq_id: types.HqId, unit_id: types.UnitId) RepairOdds {
    const t = tuning.hq_ops;
    const u = gs.unit(unit_id) orelse return .{ .skill = 7, .target = t.repair_target_base, .clean_pct = 0, .fault_pct = 0, .redo_pct = 100, .tech = .none };
    const tech = bestTechFor(gs, hq_id, u);
    const role: person_mod.Role = unit_mod.techRoleFor(u.kind) orelse .tech_mek;
    const skill: u8 = if (tech) |p| p.skill(role.primarySkill()) orelse 7 else 7;
    const target: i32 = t.repair_target_base + u.quality.maintenanceModifier();
    // 2d6 distribution, ways out of 36.
    const ways = [_]u8{ 1, 2, 3, 4, 5, 6, 5, 4, 3, 2, 1 };
    var clean: u32 = 0;
    var fault: u32 = 0;
    var redo: u32 = 0;
    for (ways, 0..) |w, i| {
        const raw: i32 = @intCast(i + 2);
        if (raw == 2) {
            redo += w; // botch counts against you too
            continue;
        }
        const margin = raw + person_mod.skillRollBonus(skill) - target;
        if (margin >= t.repair_fault_margin) clean += w else if (margin >= 0) fault += w else redo += w;
    }
    return .{
        .skill = skill,
        .target = target,
        .clean_pct = @intCast(clean * 100 / 36),
        .fault_pct = @intCast(fault * 100 / 36),
        .redo_pct = @intCast(100 - clean * 100 / 36 - fault * 100 / 36),
        .tech = if (tech) |p| p.id else .none,
    };
}

/// "tech skill 4 vs target 7 · 72% clean / 17% fault / 11% redo" for logs and queues.
pub fn repairOddsText(alloc: std.mem.Allocator, gs: *GameState, hq_id: types.HqId, unit_id: types.UnitId) ![]const u8 {
    const o = repairOdds(gs, hq_id, unit_id);
    return std.fmt.allocPrint(alloc, "tech skill {d} vs target {d} · {d}% clean / {d}% fault / {d}% redo", .{ o.skill, o.target, o.clean_pct, o.fault_pct, o.redo_pct });
}

pub const RepairResult = enum { clean, fault, redo, botch };

/// The roll itself, at the end of the bay time (MekHQ: the repair check),
/// on the bay's stream (`maintenance.Scope.stream`).
fn rollRepair(gs: *GameState, hq_id: types.HqId, unit_id: types.UnitId, stream: rng_mod.Stream) RepairResult {
    const o = repairOdds(gs, hq_id, unit_id);
    const u = gs.unit(unit_id) orelse return .redo;
    return rollRepairFor(&gs.rng, stream, o.skill, u.quality);
}

/// Shared 2d6 depot outcome table for a qualified skill and actual hull
/// quality, rolled on `stream`, the caller's (`.maintenance` for the
/// player's bays, `.rivals` for a merc company's,
/// docs/p5d-conflict-world-design.md R8). No entity lookup occurs.
pub fn rollRepairFor(rng: *rng_mod.Rng, stream: rng_mod.Stream, skill: u8, quality: types.Quality) RepairResult {
    const t = tuning.hq_ops;
    const raw = rng.roll2d6(stream);
    if (raw == 2) return .botch;
    const margin = @as(i32, raw) + person_mod.skillRollBonus(skill) - (t.repair_target_base + quality.maintenanceModifier());
    if (margin >= t.repair_fault_margin) return .clean;
    if (margin >= 0) return .fault;
    return .redo;
}

/// Apply a fault or botch to the hull, a botch's broken part picked on
/// `stream`; fills `buf` with the log tail and returns the written slice.
/// Uses bufPrint so it cannot fail after the mutation — caller must
/// pre-allocate `buf` with sufficient space (128 bytes covers every possible
/// outcome; C5 pattern, sites.zig §prepare/commit).
fn applyRepairResultBuf(gs: *GameState, u: *unit_mod.Unit, result: RepairResult, stream: rng_mod.Stream, buf: []u8) []const u8 {
    switch (result) {
        .clean, .redo => return "",
        .fault => {
            // A fault left in: the machine is fussier from here on.
            const q = @intFromEnum(u.quality);
            if (q > 0) u.quality = @enumFromInt(q - 1);
            return std.fmt.bufPrint(buf, " — with a lingering fault (quality now {s})", .{@tagName(u.quality)}) catch unreachable;
        },
        .botch => {
            var gear: u32 = 0;
            for (u.slots.items) |sl| if (sl.class != .structure and sl.condition != .destroyed and sl.condition != .missing) {
                gear += 1;
            };
            if (gear == 0) return " — botched, but nothing else to break";
            var pick = gs.rng.random(stream).uintLessThan(u32, gear);
            for (u.slots.items) |*sl| {
                if (sl.class == .structure or sl.condition == .destroyed or sl.condition == .missing) continue;
                if (pick == 0) {
                    sl.condition = .destroyed;
                    return std.fmt.bufPrint(buf, " — BOTCHED (natural 2): {s} destroyed on the bench, order another", .{sl.part_key}) catch unreachable;
                }
                pick -= 1;
            }
            return "";
        },
    }
}

/// Daily: finish due jobs, start queued jobs as slots free up, and land
/// completed construction.
pub fn runDaily(gs: *GameState) !void {
    const today = gs.clock.day_index;

    // Finish due jobs (a failed repair roll keeps the job on the bench).
    var i: usize = 0;
    while (i < gs.bay_jobs.items.len) {
        const job = &gs.bay_jobs.items[i];
        if (job.done_day == null or today < job.done_day.?) {
            i += 1;
            continue;
        }
        const completed = if (job.kind == .artillery_depot_repair) try artillery_service.completeJob(gs, i) else try completeJob(gs, job);
        if (!completed) {
            i += 1;
            continue;
        }
        _ = gs.bay_jobs.orderedRemove(i);
    }

    // Start queued jobs, FIFO, while slots are free: every HQ's bay, a merc
    // company's base included, by its own slots (docs/p5d-conflict-world-design.md R8).
    var hit = gs.hqs.iterator();
    while (hit.next()) |entry| {
        const hq_id = entry.value_ptr.id;
        var free = baySlots(gs, hq_id) -| activeJobs(gs, hq_id);
        for (gs.bay_jobs.items) |*job| {
            if (free == 0) break;
            if (job.hq != hq_id or job.started_day != null) continue;
            if (job.kind == .artillery_depot_repair and !artillery_service.jobCanWork(gs, job)) continue;
            job.started_day = today;
            job.done_day = today + job.duration_days;
            free -= 1;
            if (gs.unit(job.unit)) |u| {
                if (job.kind == .depot_repair) u.status = .repairing;
                if (job.kind == .refit) u.status = .refitting;
                if (job.kind == .reactivation) u.reactivation_done_day = job.done_day;
            }
        }
    }

    // Construction lands.
    var hit2 = gs.hqs.iterator();
    while (hit2.next()) |entry| {
        const hq = entry.value_ptr;
        if (!hq.ownedByPlayer()) continue;
        var pi: usize = 0;
        while (pi < hq.projects.items.len) {
            const p = hq.projects.items[pi];
            if (p.phase(today) != .complete) {
                pi += 1;
                continue;
            }
            if (p.facility) |kind| {
                var found = false;
                for (hq.facilities.items) |*f| {
                    if (f.kind == kind) {
                        f.level = p.target_level;
                        found = true;
                    }
                }
                if (!found) try hq.facilities.append(gs.allocator(), .{ .kind = kind, .level = p.target_level });
                try gs.log(.construction, .{ .hq = hq.id }, "[construction] {s} now level {d} at {s} — staffing requirement now {d}", .{
                    @tagName(kind), p.target_level, hq.name, hq.staffRequired().total(),
                });
            } else if (p.kind == .tier_upgrade) {
                hq.tier = .regional;
                hq.monthly_upkeep = 25_000;
                const more = [_]hq_mod.FacilityKind{ .comms, .spaceport, .hospital, .hiring_hall, .training_ground };
                for (more) |kind| {
                    if (hq.facilityLevel(kind) == 0) try hq.facilities.append(gs.allocator(), .{ .kind = kind, .level = 1 });
                }
                try gs.log(.construction, .{ .hq = hq.id }, "[construction] {s} is now a REGIONAL HQ — influence ring {d} LY, staffing requirement {d}", .{
                    hq.name, hq.influenceLy(), hq.staffRequired().total(),
                });
            }
            _ = hq.projects.orderedRemove(pi);
        }
    }
}

/// The outfit whose bay `hq_id` is (`maintenance.Scope`): the HQ's own, the
/// player's for an HQ that names nothing. A bay job's repair check, botch,
/// accident, payer and lines follow it (docs/p5d-conflict-world-design.md R8).
pub fn bayScope(gs: *GameState, hq_id: types.HqId) maintenance.Scope {
    return maintenance.Scope.of(gs.hqOutfit(hq_id));
}

const award_table = @import("../domain/award.zig").table;

/// What a due job's completion allocates and reserves before its first roll
/// (rule 12, C5q), so the commit after it cannot fail. Because the job is
/// removed only when it completes, a non-failing commit guarantees the
/// repair check rolls exactly once.
const Completion = struct {
    scope: maintenance.Scope,
    /// The hull's tech a depot accident would wound, with what wounding them
    /// needs; null when the job is no depot repair or its hull has no tech.
    accident: ?BayAccident = null,
    /// The player's `[bay]` line buffers; empty for a merc company's bay,
    /// whose work writes no line (docs/p5d-conflict-world-design.md R8-D5).
    redo_buf: []u8 = &.{},
    tail_buf: []u8 = &.{},
    complete_buf: []u8 = &.{},
};

/// A depot accident's tech and its prepared effects (`commitBayAccident`):
/// room for the wound, the order their artillery is reassigned in, and for
/// the player's tech the award room, names and line buffers.
const BayAccident = struct {
    tech: *person_mod.Person,
    replacement_ids: []types.ArtilleryFormationId,
    full_name: []const u8 = "",
    ranked_name: []const u8 = "",
    wound_buf: []u8 = &.{},
    award_bufs: [][]u8 = &.{},
    roster_buf: []u8 = &.{},
};

/// Complete a due bay job in its bay's scope (`bayScope`). Returns false
/// when the job stays on the bench (a failed repair check).
fn completeJob(gs: *GameState, job: *state_mod.BayJob) !bool {
    const c = try prepareCompletion(gs, job, bayScope(gs, job.hq));
    defer if (c.accident) |a| gs.scratch().free(a.replacement_ids);
    // ---- Commit: roll and mutate — list appends use appendAssumeCapacity,
    // string formatting uses bufPrint, both cannot fail. ----
    var date_buf: [10]u8 = undefined;
    const date = gs.clock.date.text(&date_buf);
    if ((job.kind == .depot_repair or job.kind == .refit) and !passesBenchCheck(gs, job, c, date)) return false;
    switch (job.kind) {
        .artillery_depot_repair => unreachable,
        .depot_repair => completeDepotRepair(gs, job, c, date),
        .reactivation => if (gs.unit(job.unit)) |u| {
            u.status = .ready;
            u.reactivation_done_day = null;
            writeBayLine(gs, job.hq, c.complete_buf, "{s} [bay] {s} reactivated from cold storage", .{ date, u.chassis_key });
        },
        .fabrication => completeFabrication(gs, job, c, date),
        .refit => try completeRefit(gs, job, c, date),
    }
    try payBayJob(gs, c.scope, job);
    return true;
}

/// Prepare `job`'s completion in `scope`: the player's log slots and line
/// buffers (a merc company's bay writes none), the payer (a ledger row for
/// the player; for a merc company its base, else `CorruptSave`), a
/// fabricated part's stock-map room, a refit's slot and stock room, and a
/// depot accident's effects (`prepareBayAccident`). Changes nothing a digest
/// sees.
fn prepareCompletion(gs: *GameState, job: *const state_mod.BayJob, scope: maintenance.Scope) !Completion {
    const alloc = gs.allocator();
    const player = scope.isPlayer();
    // Log budget per job kind:
    //   depot_repair: redo(1) or [tail(0-1) + complete(1) + wound(1) +
    //                 awards(0-N) + roster(0-1)] → max 4 + award_table.len
    //   refit:        redo(1) or [tail(0-1) + complete(1)]               → max 2
    //   reactivation: complete(1)                                          → 1
    //   fabrication:  complete(1)                                          → 1
    if (player) try gs.reserveLog(switch (job.kind) {
        .artillery_depot_repair => unreachable,
        .depot_repair => 4 + award_table.len,
        .refit => 2,
        .reactivation, .fabrication => 1,
    });
    if (job.cost > 0) {
        if (player) try gs.reserveLedger(1) else _ = try rivals.mercCompanyBase(gs, scope.outfit.merc_company);
    }

    // Fabrication: the stock-map may need a new key slot.
    if (job.kind == .fabrication) {
        const fab_site: types.Site = .{ .hq = job.hq };
        if (gs.stockMap(fab_site)) |m| try m.ensureUnusedCapacity(gs.allocator(), 1);
    }

    // Refit: pre-reserve applyRefit's slot and stock-map capacity before the
    // repair roll so its own prepare-phase ensureUnusedCapacity calls are
    // no-ops (idempotent) on re-entry.
    if (job.kind == .refit) {
        for (gs.refit_plans.items) |*plan| {
            if (plan.unit != job.unit or !plan.committed) continue;
            const u = gs.unit(plan.unit) orelse break;
            var n_installs: usize = 0;
            for (plan.ops.items) |op| if (op == .install) {
                n_installs += 1;
            };
            try u.slots.ensureUnusedCapacity(gs.allocator(), n_installs);
            for (plan.ops.items) |op| {
                if (op != .remove) continue;
                for (u.slots.items) |s| {
                    if (std.mem.eql(u8, s.slot_key, op.remove) and s.condition == .ok) {
                        const dest_map = gs.stockMap(.{ .hq = job.hq }) orelse break;
                        try dest_map.ensureUnusedCapacity(gs.allocator(), 1);
                        break;
                    }
                }
            }
            break;
        }
    }

    var c: Completion = .{ .scope = scope };
    // Pre-allocate log-line buffers (commit tail uses bufPrint — cannot fail).
    // 256 bytes covers the date prefix, chassis_key, kind tag, and any tail.
    if (player) {
        if (job.kind == .depot_repair or job.kind == .refit) {
            c.redo_buf = try alloc.alloc(u8, 256);
            c.tail_buf = try alloc.alloc(u8, 256);
        }
        c.complete_buf = try alloc.alloc(u8, 256);
    }
    if (job.kind == .depot_repair) c.accident = try prepareBayAccident(gs, job, player);
    return c;
}

/// A depot repair's accident prepared (`BayAccident`); null when its hull
/// has no tech. The artillery reassignment order is allocated last, in
/// `gs.scratch()`, so an earlier failure leaves nothing to free; the caller
/// frees it.
fn prepareBayAccident(gs: *GameState, job: *const state_mod.BayJob, player: bool) !?BayAccident {
    const u = gs.unit(job.unit) orelse return null;
    if (u.tech == .none) return null;
    const t = gs.person(u.tech) orelse return null;
    const alloc = gs.allocator();
    var a: BayAccident = .{ .tech = t, .replacement_ids = &.{} };
    try t.injuries.ensureUnusedCapacity(alloc, 1);
    if (player) {
        a.full_name = try t.fullName(alloc);
        a.ranked_name = try t.rankedName(alloc);
        a.wound_buf = try alloc.alloc(u8, 256);
        a.award_bufs = try alloc.alloc([]u8, award_table.len);
        for (a.award_bufs) |*buf| buf.* = try alloc.alloc(u8, 256);
        a.roster_buf = try alloc.alloc(u8, 256);
        try t.awards.ensureUnusedCapacity(alloc, award_table.len);
    }
    a.replacement_ids = try maintenance.replacementOrder(gs.scratch(), gs, t.id);
    return a;
}

/// Write a `[bay]` line at `hq` into `buf`, allocated by preparation; a merc
/// company's bay has no buffer and writes nothing
/// (docs/p5d-conflict-world-design.md R8-D5). Cannot fail.
fn writeBayLine(gs: *GameState, hq: types.HqId, buf: []u8, comptime fmt: []const u8, args: anytype) void {
    if (buf.len == 0) return;
    const line = std.fmt.bufPrint(buf, fmt, args) catch unreachable;
    gs.event_log.appendAssumeCapacity(.{ .day = gs.clock.day_index, .category = .construction, .hq = hq, .text = line });
}

/// The repair check at the end of a depot repair's or refit's bay time, on
/// its bay's stream (`maintenance.Scope.stream`). False when it fails: the
/// work is redone, the job's done day moved out by `repair_redo_bp` of its
/// duration. Otherwise its fault or botch lands on the hull. Cannot fail.
fn passesBenchCheck(gs: *GameState, job: *state_mod.BayJob, c: Completion, date: []const u8) bool {
    const stream = c.scope.stream();
    const result = rollRepair(gs, job.hq, job.unit, stream);
    if (result == .redo) {
        const redo = @max(1, types.applyBp(@as(i64, job.duration_days), tuning.hq_ops.repair_redo_bp));
        job.done_day = gs.clock.day_index + @as(u32, @intCast(redo));
        if (gs.unit(job.unit)) |u| writeBayLine(gs, job.hq, c.redo_buf, "{s} [bay] {s} {s} failed the check — the work is redone ({d} more day{s})", .{
            date, u.chassis_key, @tagName(job.kind), redo, if (redo == 1) "" else "s",
        });
        return false;
    }
    if (gs.unit(job.unit)) |u| {
        var result_buf: [128]u8 = undefined;
        const tail = applyRepairResultBuf(gs, u, result, stream, &result_buf);
        if (tail.len > 0) writeBayLine(gs, job.hq, c.tail_buf, "{s} [bay] {s} {s}{s}", .{ date, u.chassis_key, @tagName(job.kind), tail });
    }
    return true;
}

/// A depot repair done: every structure slot whole, the wreck cause cleared
/// and the hull off the bench. Big jobs hurt people: snake-eyes on 2d6
/// (≈3%) on the bay's wound stream injures the hull's tech on the last day
/// of the rebuild (`commitBayAccident`). Cannot fail.
fn completeDepotRepair(gs: *GameState, job: *const state_mod.BayJob, c: Completion, date: []const u8) void {
    const u = gs.unit(job.unit) orelse return;
    for (u.slots.items) |*s| {
        if (s.class == .structure) s.condition = .ok;
    }
    u.wreck = .none;
    if (u.status == .repairing) u.status = .ready;
    writeBayLine(gs, job.hq, c.complete_buf, "{s} [bay] {s} structural repair complete", .{ date, u.chassis_key });
    const stream = c.scope.woundStream();
    if (gs.rng.roll2d6(stream) == 2 and u.tech != .none) {
        const days: u32 = tuning.maintenance.bay_accident_days_base + gs.rng.roll2d6(stream);
        if (c.accident) |a| if (a.tech.status == .active) commitBayAccident(gs, c.scope, a, days, date);
    }
}

/// Wound the depot's tech `a.tech` for a bay accident of `days`: the
/// severity by its days, the location and any permanence rolled on `scope`'s
/// wound stream and committed by `medical.commitWound`, then every hull they
/// covered handed to a free tech of their own outfit
/// (`maintenance.replaceTechReferences`). Only the player's tech earns
/// awards and gets the `[award]`, `[medbay]` and `[roster]` lines
/// (docs/p5d-conflict-world-design.md R8-D5). Allocation-free:
/// `prepareBayAccident` reserved everything.
fn commitBayAccident(gs: *GameState, scope: maintenance.Scope, a: BayAccident, days: u32, date: []const u8) void {
    const today = gs.clock.day_index;
    const it = a.tech;
    const stream = scope.woundStream();
    const severity: u8 = if (days <= tuning.maintenance.injury_days_serious) 1 else if (days <= tuning.maintenance.injury_days_crippling) 2 else 3;
    const location = medical.rollLocation(gs, .accident, stream);
    const permanent = severity >= 3 and (location == .head or location == .internal) and gs.rng.roll2d6(stream) <= tuning.medical.permanent_target;
    medical.commitWound(gs, it, .{ .severity = severity, .location = location, .permanent = permanent });
    if (scope.isPlayer()) {
        // The Wound Badge and any other award the wound makes due
        // (`personnel.checkAwards`), its room reserved.
        for (award_table, 0..) |aw, ai| {
            if (it.hasAward(aw.key)) continue;
            if (it.counter(aw.kind, today) < aw.threshold) continue;
            it.awards.appendAssumeCapacity(aw.key);
            it.last_award_day = today;
            it.morale = @intCast(@min(100, @as(u32, it.morale) + aw.morale));
            const award_line = std.fmt.bufPrint(a.award_bufs[ai], "{s} [award] {s} receives the {s} ({s} {d})", .{
                date,                       a.ranked_name, aw.name, @tagName(aw.kind),
                it.counter(aw.kind, today),
            }) catch unreachable;
            gs.event_log.appendAssumeCapacity(.{
                .day = today,
                .category = .rotation,
                .company = gs.companyOf(it.assigned_force),
                .hq = it.posted_hq,
                .contract = .none,
                .text = award_line,
            });
        }
        const wound_line = std.fmt.bufPrint(a.wound_buf, "{s} [medbay] {s} wounded (bay accident): {s} {s}{s}", .{
            date,                            a.full_name,
            medical.severityLabel(severity), @tagName(location),
            if (permanent) " — permanent" else "",
        }) catch unreachable;
        gs.event_log.appendAssumeCapacity(.{
            .day = today,
            .category = .medical,
            .company = gs.companyOf(it.assigned_force),
            .hq = .none,
            .contract = .none,
            .text = wound_line,
        });
    }
    const tech_company = gs.companyOf(it.assigned_force);
    const replacements = maintenance.replaceTechReferences(gs, it.id, a.replacement_ids);
    if (!scope.isPlayer() or replacements.swapped + replacements.open == 0) return;
    const roster_line = std.fmt.bufPrint(a.roster_buf, "{s} [roster] {d} hull(s) reassigned to free techs, {d} left without a tech", .{
        date, replacements.swapped, replacements.open,
    }) catch unreachable;
    gs.event_log.appendAssumeCapacity(.{
        .day = today,
        .category = .medical,
        .company = tech_company,
        .hq = .none,
        .contract = .none,
        .text = roster_line,
    });
}

/// A fabricated component lands on its bay's warehouse shelf, or is
/// scrapped when the warehouse has no room for it. Cannot fail.
fn completeFabrication(gs: *GameState, job: *const state_mod.BayJob, c: Completion, date: []const u8) void {
    const site: types.Site = .{ .hq = job.hq };
    const room = sites.siteFreeTons(gs, site) / @max(1, part_mod.tons(job.item_key));
    // Capacity pre-reserved in preparation; addStock cannot fail for a new key.
    if (room > 0) gs.addStock(site, job.item_key, 1) catch unreachable;
    writeBayLine(gs, job.hq, c.complete_buf, "{s} [bay] fabricated {s}{s}", .{ date, job.item_key, if (room == 0) " — no warehouse room, scrapped" else "" });
}

/// A refit done: the committed plan lands on the hull and removed mounts go
/// back on the shelf. `refit.applyRefit` is atomic (prepare + commit); its
/// prepare-phase allocations are idempotent with the reservations
/// preparation made, so this call cannot leave the hull half-applied.
fn completeRefit(gs: *GameState, job: *const state_mod.BayJob, c: Completion, date: []const u8) !void {
    const u = gs.unit(job.unit) orelse return;
    var pi: usize = 0;
    while (pi < gs.refit_plans.items.len) : (pi += 1) {
        const plan = &gs.refit_plans.items[pi];
        if (plan.unit != job.unit or !plan.committed) continue;
        try refit_m.applyRefit(gs, plan, .{ .hq = job.hq });
        _ = gs.refit_plans.orderedRemove(pi);
        break;
    }
    if (u.status == .refitting) u.status = .ready;
    writeBayLine(gs, job.hq, c.complete_buf, "{s} [bay] {s} refit complete — {d} mounts fitted", .{ date, u.chassis_key, u.slots.items.len });
}

/// Pay a completed job's bill through its bay's payer: the player's HQ
/// treasury at the commander's `costMultBp(.repair)`, or a merc company's
/// base funds at the full rate with no ledger row
/// (`rivals.chargeMercCompanyFunds`; docs/p5d-conflict-world-design.md
/// R8-D1). Preparation reserved the ledger row or found the base.
fn payBayJob(gs: *GameState, scope: maintenance.Scope, job: *const state_mod.BayJob) !void {
    if (job.cost <= 0) return;
    switch (scope.outfit) {
        .player => try gs.postTreasury(.{ .hq = job.hq }, .{
            .day = gs.clock.day_index,
            .amount = -types.applyBp(job.cost, commander_mod.costMultBp(gs.commander, .repair)),
            .category = .maintenance,
            .hq = job.hq,
            .note = @tagName(job.kind),
        }),
        .merc_company => |id| try rivals.chargeMercCompanyFunds(gs, id, job.cost),
    }
}

// ---- C4b HQ/network command handlers moved from commands.zig ----

/// A world is reachable for founding if a ring or beachhead band covers
/// it, or the player has worked a contract there (another outfit's
/// contract opens no world to the player, `GameState.contractOwnedByPlayer`).
fn reachable(gs: *GameState, world: *const planet_mod.Planet) bool {
    var hit = gs.hqs.iterator();
    while (hit.next()) |entry| {
        const hq = entry.value_ptr;
        if (!hq.ownedByPlayer()) continue;
        const hq_world = planet_mod.find(hq.planet_key) orelse continue;
        if (market_mod.visibilityFor(planet_mod.distanceLy(hq_world, world), hq.influenceLy()) != .hidden) return true;
    }
    var cit = gs.contracts.iterator();
    while (cit.next()) |entry| {
        if (gs.contractOwnedByPlayer(entry.value_ptr) and std.mem.eql(u8, entry.value_ptr.planet_key, world.key)) return true;
    }
    return false;
}

/// Found a field HQ on a reachable world.
pub fn foundHq(gs: *GameState, name: []const u8, planet_key: []const u8) !types.HqId {
    const world = planet_mod.find(planet_key) orelse return error.UnknownPlanet;
    if (!reachable(gs, world)) return error.NotReachable;
    const cost: types.CBills = tuning.hq.found_field_hq_cost;
    if (gs.treasuryBalance(.outfit) < cost) return error.InsufficientTreasury;
    // The HQ is built and its slots reserved before the money moves.
    const hq = founding.prepareHq(gs, name, .field, world.key) catch |err| switch (err) {
        error.UnknownPlanet => return error.UnknownPlanet,
        error.NotReachable => return error.NotReachable,
        error.HqIdExhausted => return error.HqIdExhausted,
        error.CorruptSave => return error.CorruptSave,
        error.OutOfMemory => return error.OutOfMemory,
    };
    try gs.hqs.ensureUnusedCapacity(gs.allocator(), 1);
    try gs.reserveLedger(1);
    var date_buf: [10]u8 = undefined;
    const line = try std.fmt.allocPrint(
        gs.allocator(),
        "{s} [network] field HQ \"{s}\" founded on {s} — post staff, send funds, link it",
        .{ gs.clock.date.text(&date_buf), name, world.name },
    );
    try gs.reserveLog(1);
    // ---- commit: no fallible operation past this point ----
    try treasury.debit(gs, .outfit, .{
        .day = gs.clock.day_index,
        .amount = -cost,
        .category = .hq_construction,
        .note = "field HQ founded",
    });
    const id = gs.commitHq(hq);
    gs.event_log.appendAssumeCapacity(.{
        .day = gs.clock.day_index,
        .category = .construction,
        .hq = id,
        .text = line,
    });
    return id;
}

/// Field → regional tier upgrade.
pub fn upgradeTier(gs: *GameState, hq_id: types.HqId) !void {
    const h = gs.hqs.getPtr(hq_id) orelse return error.UnknownHq;
    if (h.tier != .field) return error.MaxLevel;
    for (h.projects.items) |p| if (p.kind == .tier_upgrade) return error.ProjectInProgress;
    if (gs.treasuryBalance(.{ .hq = hq_id }) < tier_upgrade_cost) return error.InsufficientTreasury;
    try gs.reserveLedger(1);
    startTierUpgrade(gs, hq_id) catch |err| switch (err) {
        error.ProjectInProgress => return error.ProjectInProgress,
        error.MaxLevel => return error.MaxLevel,
        error.UnknownHq => return error.UnknownHq,
        error.OutOfMemory => return error.OutOfMemory,
    };
    try treasury.debit(gs, .{ .hq = hq_id }, .{
        .day = gs.clock.day_index,
        .amount = -tier_upgrade_cost,
        .category = .hq_construction,
        .hq = hq_id,
        .note = "regional upgrade",
    });
}

/// Recruit and post admins until an HQ meets its staffing requirement.
pub fn autostaff(gs: *GameState, hq_id: types.HqId) !void {
    _ = staffHqToRequirement(gs, hq_id) catch |err| switch (err) {
        error.UnknownHq => return error.UnknownHq,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// Fabricate structural components in the HQ mek bay, paid up front at
/// `fabricationCost` by the HQ's own outfit: the player's HQ treasury
/// through the ledger, or a merc company's base funds with no ledger row,
/// refused `InsufficientTreasury` when they are short
/// (docs/p5d-conflict-world-design.md R8-D1, R8-D2). A refusal changes
/// nothing.
pub fn fabricate(gs: *GameState, hq_id: types.HqId, part_key: []const u8, quantity: u32) !void {
    var actual_hq = hq_id;
    if (actual_hq == .none) actual_hq = gs.seat();
    const hq = gs.hqs.getPtr(actual_hq) orelse return error.UnknownHq;
    const def = part_mod.find(part_key) orelse return error.UnknownPart;
    if (!part_mod.isComponent(def.key)) return error.NotAComponent;
    if (baySlots(gs, actual_hq) == 0) return error.NoBay;
    if (!canFabricate(gs, actual_hq, def.key)) return error.BayTooSmall;
    const total = fabricationCost(gs, hq.outfit, def.key, quantity).?;
    try gs.bay_jobs.ensureUnusedCapacity(gs.allocator(), quantity);
    switch (hq.outfit) {
        .player => {
            try gs.reserveLedger(1);
            try treasury.debit(gs, .{ .hq = actual_hq }, .{
                .day = gs.clock.day_index,
                .amount = -total,
                .category = .fabrication,
                .hq = actual_hq,
                .note = def.name,
            });
        },
        .merc_company => |id| {
            if (try rivals.mercCompanyFunds(gs, id) < total) return error.InsufficientTreasury;
            try rivals.chargeMercCompanyFunds(gs, id, total);
        },
    }
    try queueFabrication(gs, actual_hq, def.key, quantity);
}

/// Build or level up a facility at an HQ.
pub fn upgradeFacility(gs: *GameState, hq_id: types.HqId, kind: hq_mod.FacilityKind) !void {
    const hq = gs.hqs.getPtr(hq_id) orelse return error.UnknownHq;
    if (upgradeBlock(gs, hq_id, kind)) |why| return switch (why) {
        .in_progress => error.ProjectInProgress,
        .maxed => error.MaxLevel,
        .funds_short => error.InsufficientTreasury,
    };
    const to_level = hq.facilityLevel(kind) + 1;
    const cost = hq_mod.upgradeCost(kind, to_level);
    try hq.projects.ensureUnusedCapacity(gs.allocator(), 1);
    try gs.reserveLedger(1);
    try treasury.debit(gs, .{ .hq = hq_id }, .{
        .day = gs.clock.day_index,
        .amount = -cost,
        .category = .hq_construction,
        .hq = hq_id,
        .note = @tagName(kind),
    });
    startUpgrade(gs, hq_id, kind) catch |err| switch (err) {
        error.ProjectInProgress => return error.ProjectInProgress,
        error.MaxLevel => return error.MaxLevel,
        error.UnknownHq => return error.UnknownHq,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// Sell off an HQ (not the last one; companies must be reassigned first).
pub fn sellHq(gs: *GameState, hq_id: types.HqId) !void {
    const h = gs.hqs.getPtr(hq_id) orelse return error.UnknownHq;
    // The seat once this HQ goes: the player's first other HQ, if any.
    var surviving_seat: types.HqId = .none;
    for (gs.hqs.values()) |*other| if (other.ownedByPlayer() and other.id != hq_id) {
        surviving_seat = other.id;
        break;
    };
    if (surviving_seat == .none) return error.LastHq;
    if (toe.companiesAtHq(gs, hq_id) > 0) return error.HqInUse;
    if (artillery.hqHasCarriers(gs, hq_id)) return error.HqInUse;
    for (gs.forces.values()) |f| if (f.ownedByPlayer() and f.supplying_hq == hq_id) return error.HqInUse;
    if (gs.retired_hqs.contains(hq_id)) return error.CorruptSave;
    // Names are campaign-arena owned (founding/load); removing a map entry
    // never frees its bytes. The archive retains those exact lifetime-safe bytes.
    const retired: hq_mod.RetiredHq = .{ .id = hq_id, .name = h.name, .planet_key = h.planet_key, .tier = h.tier, .sold_day = gs.clock.day_index };
    try gs.retired_hqs.ensureUnusedCapacity(gs.allocator(), 1);
    const value = market_mod.hqSaleProceeds(h);
    const name = h.name;
    const posting = try gs.prepareTreasuryPosting(.outfit, .{ .day = gs.clock.day_index, .amount = value, .category = .unit_sale, .note = "HQ sold" });
    const log = try gs.prepareLog(.market, .{ .hq = hq_id }, "[sale] {s} sold off for {d}", .{ name, value });
    // ---- commit: archive, cleanup, proceeds and log cannot fail ----
    gs.retired_hqs.putAssumeCapacity(hq_id, retired);
    cleanupSoldHq(gs, hq_id, surviving_seat);
    gs.commitTreasuryPosting(posting);
    gs.commitLog(log);
}

/// Remove operational children only; retained history keeps the permanent ID.
fn cleanupSoldHq(gs: *GameState, hq_id: types.HqId, surviving_seat: types.HqId) void {
    var pit = gs.people.iterator();
    while (pit.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.posted_hq == hq_id) {
        e.value_ptr.posted_hq = .none;
    };
    var i: usize = 0;
    while (i < gs.bay_jobs.items.len) {
        if (gs.bay_jobs.items[i].hq == hq_id) {
            if (gs.unit(gs.bay_jobs.items[i].unit)) |u| {
                if (u.status == .repairing) u.status = .damaged;
                if (u.status == .refitting) u.status = .ready;
            }
            _ = gs.bay_jobs.orderedRemove(i);
        } else i += 1;
    }
    i = 0;
    while (i < gs.hq_links.items.len) {
        const l = gs.hq_links.items[i];
        if (l.a == hq_id or l.b == hq_id) _ = gs.hq_links.orderedRemove(i) else i += 1;
    }
    i = 0;
    while (i < gs.candidates.items.len) {
        if (gs.candidates.items[i].hq == hq_id) _ = gs.candidates.orderedRemove(i) else i += 1;
    }
    i = 0;
    while (i < gs.market_listings.items.len) {
        if (gs.market_listings.items[i].hq == hq_id) _ = gs.market_listings.orderedRemove(i) else i += 1;
    }
    // Its standing orders, reorder points and the goods on the road
    // to it go with it; transports berthed there move to the seat.
    i = 0;
    while (i < gs.policies.items.len) {
        if (std.meta.eql(gs.policies.items[i].entity, .{ .hq = hq_id })) _ = gs.policies.orderedRemove(i) else i += 1;
    }
    i = 0;
    while (i < gs.stock_policies.items.len) {
        if (gs.stock_policies.items[i].hq == hq_id) _ = gs.stock_policies.orderedRemove(i) else i += 1;
    }
    for (gs.part_orders.items) |*o| if (o.inFlight() and std.meta.eql(o.dest, .{ .hq = hq_id })) {
        o.status = .cancelled;
    };
    // Money already dispatched to the sold HQ still lands — at the outfit.
    for (gs.fund_couriers.items) |*c| if (std.meta.eql(c.to, .{ .hq = hq_id })) {
        c.to = .outfit;
    };
    artillery.removeHqOffers(gs, hq_id);
    i = 0;
    while (i < gs.contract_offers.items.len) {
        if (gs.contract_offers.items[i].offer_hq == hq_id) _ = gs.contract_offers.orderedRemove(i) else i += 1;
    }
    _ = gs.hqs.orderedRemove(hq_id);
    var uit2 = gs.units.iterator();
    while (uit2.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.berth_hq == hq_id) {
        e.value_ptr.berth_hq = surviving_seat;
    };
    refreshHqStaffing(gs);
}

/// One HQ reference owner: historical provenance may name a retired identity;
/// actionable services and destinations always require a live HQ.
pub fn validateHqReference(gs: *const GameState, id: types.HqId, historical: bool) error{CorruptSave}!void {
    if (id == .none) return;
    if (gs.hqs.contains(id)) return;
    if (historical and gs.retired_hqs.contains(id)) return;
    return error.CorruptSave;
}

pub fn maxHqIdentity(gs: *const GameState) u32 {
    var max: u32 = 0;
    for (gs.hqs.keys()) |id| max = @max(max, @intFromEnum(id));
    for (gs.retired_hqs.keys()) |id| max = @max(max, @intFromEnum(id));
    return max;
}

/// Integrity of the archive and the bounded HQ reference matrix. Persistence
/// consumes this after decoding; no operational owner consults the archive.
pub fn validateHqHistory(gs: *const GameState) error{CorruptSave}!void {
    for (gs.retired_hqs.keys(), gs.retired_hqs.values()) |id, h| {
        if (id == .none or h.id != id or gs.hqs.contains(id) or h.sold_day > gs.clock.day_index or planet_mod.find(h.planet_key) == null) return error.CorruptSave;
    }
    for (gs.ledger.transactions.items) |t| try validateHqReference(gs, t.hq, true);
    for (gs.event_log.items) |e| try validateHqReference(gs, e.hq, true);
    // Every outfit's contracts: integrity validation sees every owner.
    for (gs.contracts.values()) |c| try validateHqReference(gs, c.offer_hq, true);
    for (gs.contract_offers.items) |c| try validateHqReference(gs, c.offer_hq, false);
    for (gs.part_orders.items) |o| switch (o.dest) {
        .hq => |id| try validateHqReference(gs, id, !o.inFlight()),
        else => {},
    };
    for (gs.units.values()) |u| try validateHqReference(gs, u.berth_hq, false);
    for (gs.forces.values()) |f| try validateHqReference(gs, f.supplying_hq, false);
    for (gs.people.values()) |p| try validateHqReference(gs, p.posted_hq, false);
    for (gs.bay_jobs.items) |j| try validateHqReference(gs, j.hq, false);
    for (gs.hq_links.items) |l| {
        try validateHqReference(gs, l.a, false);
        try validateHqReference(gs, l.b, false);
    }
    for (gs.candidates.items) |c| try validateHqReference(gs, c.hq, false);
    for (gs.market_listings.items) |l| try validateHqReference(gs, l.hq, false);
    for (gs.stock_policies.items) |p| try validateHqReference(gs, p.hq, false);
    for (gs.fund_couriers.items) |c| switch (c.to) {
        .hq => |id| try validateHqReference(gs, id, false),
        else => {},
    };
    for (gs.policies.items) |p| switch (p.entity) {
        .hq => |id| try validateHqReference(gs, id, false),
        else => {},
    };
}

test "free HQ sale prepares ledger and log before deleting its artillery offers" {
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .quartermaster);
    const other = try @import("founding.zig").foundHq(&gs, "Other", .regional, "skye");
    try artillery.syncMarkets(&gs);
    try std.testing.expectEqual(@as(usize, 2), gs.artillery_offers.items.len);
    const before = digest.stateHash(&gs);
    const arena_state = gs.arena.state;
    const child = gs.arena.child_allocator;
    gs.arena.state = .{};
    gs.arena.child_allocator = std.testing.failing_allocator;
    try std.testing.expectError(error.OutOfMemory, sellHq(&gs, other));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    gs.arena.state = arena_state;
    gs.arena.child_allocator = child;
    const funds = gs.funds;
    const value = market_mod.hqSaleProceeds(gs.hqs.getPtr(other).?);
    try sellHq(&gs, other);
    try std.testing.expectEqual(funds + value, gs.funds);
    try std.testing.expect(!gs.hqs.contains(other));
    try std.testing.expectEqual(@as(usize, 1), gs.artillery_offers.items.len);
    try artillery.validate(&gs);
}

/// Send a hull to the depot for structural repair; returns the HQ whose bay took it.
pub fn depot(gs: *GameState, unit_id: types.UnitId) !types.HqId {
    const u = gs.unit(unit_id) orelse return error.UnknownUnit;
    if (!u.needsDepot()) return error.NothingToRepair;
    if (posture.isCompanyDeployed(gs, gs.companyOf(u.force))) return error.UnitDeployed;
    if (!posture.isCompanyHome(gs, gs.companyOf(u.force))) return error.UnitAway;
    const queued = queueDepotRepair(gs, unit_id) catch |err| return switch (err) {
        error.NoHq => error.NoHq,
        error.NoBay => error.NoBay,
        error.UnknownUnit => error.UnknownUnit,
        error.WrittenOff => error.WrittenOff,
        error.MissingComponents => error.MissingComponents,
        error.OutOfMemory => error.OutOfMemory,
    };
    if (!queued) return error.MissingComponents;
    return depotHqFor(gs, u);
}

/// Reactivate a mothballed hull (queues a bay job).
pub fn reactivate(gs: *GameState, unit_id: types.UnitId) !void {
    const u = gs.unit(unit_id) orelse return error.UnknownUnit;
    if (u.status != .mothballed) return error.NotMothballed;
    if (hasJobForUnit(gs, unit_id)) return error.ProjectInProgress;
    try queueReactivation(gs, unit_id);
}

// ---- C4b exec wrappers ----
const Error = commands.Error;
const Result = commands.Result;
const Command = commands.Command;

pub fn execFoundHq(gs: *GameState, f: @FieldType(Command, "found_hq")) Error!Result {
    const hq_id = foundHq(gs, f.name, f.planet_key) catch |err| return @errorCast(err);
    return .{ .created_hq = hq_id };
}

pub fn execUpgradeTier(gs: *GameState, hq_id: @FieldType(Command, "upgrade_tier")) Error!Result {
    upgradeTier(gs, hq_id) catch |err| return @errorCast(err);
    return .{};
}

pub fn execAutostaff(gs: *GameState, hq_id: @FieldType(Command, "autostaff")) Error!Result {
    autostaff(gs, hq_id) catch |err| return @errorCast(err);
    return .{};
}

pub fn execSellHq(gs: *GameState, hq_id: @FieldType(Command, "sell_hq")) Error!Result {
    sellHq(gs, hq_id) catch |err| return @errorCast(err);
    return .{};
}

pub fn execReactivate(gs: *GameState, unit_id: @FieldType(Command, "reactivate")) Error!Result {
    reactivate(gs, unit_id) catch |err| return @errorCast(err);
    return .{};
}

pub fn execFabricate(gs: *GameState, f0: @FieldType(Command, "fabricate")) Error!Result {
    if (f0.quantity > tuning.market.fab_max_qty) return Error.TooManyFabricated;
    fabricate(gs, f0.hq, f0.part_key, f0.quantity) catch |err| return @errorCast(err);
    return .{};
}

pub fn execUpgradeFacility(gs: *GameState, u: @FieldType(Command, "upgrade_facility")) Error!Result {
    upgradeFacility(gs, u.hq, u.kind) catch |err| return @errorCast(err);
    return .{};
}

pub fn execDepot(gs: *GameState, unit_id: @FieldType(Command, "depot")) Error!Result {
    const hq_id = depot(gs, unit_id) catch |err| return @errorCast(err);
    return .{ .hq = hq_id };
}

pub fn execCoverShortfall(gs: *GameState, c: @FieldType(Command, "cover_shortfall")) Error!Result {
    if (canFabricate(gs, c.hq, c.part_key)) {
        var res = try commands.execute(gs, .{ .fabricate = .{ .hq = c.hq, .part_key = c.part_key, .quantity = c.quantity } });
        res.fabricated = true;
        return res;
    }
    return commands.execute(gs, .{ .order_part = .{ .part_key = c.part_key, .quantity = c.quantity, .dest = .{ .hq = c.hq } } });
}

test "fabricate propagates OutOfMemory and changes nothing" {
    // `outer` owns every byte the campaign arena ever hands out, so
    // detaching the arena's own headroom tracking below cannot leak.
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 55 });
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const hq_id = gs.seat();
    const funds_before = gs.hqs.values()[0].funds;
    const jobs_before = gs.bay_jobs.items.len;
    const stock_before = gs.stockCount(.{ .hq = hq_id }, "comp_leg");

    // Discard the arena's spare headroom and fail every further allocation
    // (calibrated: 500 bytes fails at `fabricate`'s very first step,
    // `bay_jobs.ensureUnusedCapacity`, verified against a stack trace):
    // the refusal must surface as OutOfMemory before the debit or the bay
    // job queue it reserves capacity for, not queue a job or spend funds.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    const buf = try std.testing.allocator.alloc(u8, 500);
    defer std.testing.allocator.free(buf);
    var fba = std.heap.FixedBufferAllocator.init(buf);
    gs.arena.child_allocator = fba.allocator();

    try std.testing.expectError(error.OutOfMemory, commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_leg", .quantity = 3 } }));
    try std.testing.expectEqual(funds_before, gs.hqs.values()[0].funds);
    try std.testing.expectEqual(jobs_before, gs.bay_jobs.items.len);
    try std.testing.expectEqual(stock_before, gs.stockCount(.{ .hq = hq_id }, "comp_leg"));
}

test "depot propagates OutOfMemory instead of mapping it to NoBay" {
    // `outer` owns every byte the campaign arena ever hands out, so
    // detaching the arena's own headroom tracking below cannot leak.
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 4001 });
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    u.slots.items[1].condition = .destroyed; // ct.structure -> comp_ct, seeded on the shelf

    // Discard the arena's spare headroom and fail every further allocation:
    // queueDepotRepair's bay-job append must surface as OutOfMemory, not NoBay.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, depot(&gs, uid));
}

test "queueDepotRepair leaves stock unchanged when bay-job allocation fails" {
    const digest = @import("digest.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 4002 });
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const hq_id = gs.seat();
    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    u.slots.items[1].condition = .destroyed; // ct.structure -> needs comp_ct

    // Verify the component is on the shelf (founding seeds it).
    try std.testing.expect(gs.stockCount(.{ .hq = hq_id }, "comp_ct") > 0);

    const before = digest.stateHash(&gs);

    // Block every further allocation: ensureUnusedCapacity on
    // bay_jobs must fail before any stock is consumed.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, queueDepotRepair(&gs, uid));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "repair odds favour the sharper tech and the better hull; the parts sum to 100" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1212 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const hq_id = gs.seat();
    const uid = try gs.addUnit("AS7-D");
    const none = repairOdds(&gs, hq_id, uid); // no tech at all: skill 7
    try std.testing.expectEqual(@as(u32, 100), @as(u32, none.clean_pct) + none.fault_pct + none.redo_pct);
    const tech = try gs.hirePerson("Ace", "Wrench", .tech_mek);
    try gs.person(tech).?.skills.put(gs.allocator(), .tech_mek, 2);
    gs.unit(uid).?.tech = tech;
    const ace = repairOdds(&gs, hq_id, uid);
    try std.testing.expect(ace.clean_pct > none.clean_pct);
    try std.testing.expectEqual(tech, ace.tech);
    gs.unit(uid).?.quality = .a; // the worst machine
    const worst = repairOdds(&gs, hq_id, uid);
    try std.testing.expect(worst.clean_pct < ace.clean_pct);
    try std.testing.expect(worst.target > ace.target);
}

test "bays are slots: jobs queue when full and finish in order" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 31 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer); // mek_bay lv1 → 2 slots
    const hq_id = gs.seat();

    try queueFabrication(&gs, hq_id, "comp_arm", 3); // 6 days each, 3 jobs, 2 slots
    try runDaily(&gs);
    try std.testing.expectEqual(@as(u32, 2), activeJobs(&gs, hq_id));

    gs.clock.day_index += 6;
    try runDaily(&gs); // two finish, third starts
    try std.testing.expectEqual(@as(u32, 1 + 2), gs.stockCount(.{ .hq = hq_id }, "comp_arm")); // 1 seeded
    try std.testing.expectEqual(@as(u32, 1), activeJobs(&gs, hq_id));
    gs.clock.day_index += 6;
    try runDaily(&gs);
    try std.testing.expectEqual(@as(u32, 4), gs.stockCount(.{ .hq = hq_id }, "comp_arm"));
    try std.testing.expectEqual(@as(usize, 0), gs.bay_jobs.items.len);
}

test "depot repair needs the right components, then holds a bay" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 32 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const hq_id = gs.seat();
    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    u.slots.items[1].condition = .destroyed; // ct.structure → comp_ct
    u.slots.items[6].condition = .destroyed; // ll.structure → comp_leg

    // Warehouse seeded with one of each component: both available.
    try std.testing.expect(try queueDepotRepair(&gs, uid));
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = hq_id }, "comp_ct"));
    try runDaily(&gs);
    try std.testing.expectEqual(unit_mod.UnitStatus.repairing, u.status);

    // The bench keeps a job that fails its repair check, so walk
    // the days until it is off the bench.
    gs.clock.day_index += 7 + 5 * 2;
    var days: u32 = 0;
    while (hasJobForUnit(&gs, uid) and days < 200) : (days += 1) {
        try runDaily(&gs);
        gs.clock.day_index += 1;
    }
    try std.testing.expect(!u.needsDepot());
    try std.testing.expectEqual(unit_mod.UnitStatus.ready, u.status);

    // Second wreck with no components left: refused, nothing consumed.
    const uid2 = try gs.addUnit("SHD-2H");
    gs.unit(uid2).?.slots.items[1].condition = .destroyed;
    try std.testing.expect(!(try queueDepotRepair(&gs, uid2)));
}

test "vehicle depot repair uses the shared structural demand and mechanic owner" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 3201 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const hq = gs.seat();
    const vehicle = try gs.addUnit("SCP-1N");
    const mechanic = try gs.hirePerson("V", "Tech", .tech_mechanic);
    gs.unit(vehicle).?.markWrecked();
    const component = part_mod.componentFor("chassis.structure", gs.unit(vehicle).?.chassis_key);
    while (gs.takeStock(.{ .hq = hq }, component, 1)) {}
    try gs.addStock(.{ .hq = hq }, component, 1);
    try @import("crew.zig").assignSlot(&gs, vehicle, .tech, mechanic);
    try std.testing.expectEqual(unit_mod.techRoleFor(.vehicle).?, gs.person(mechanic).?.role);
    var needs: [max_depot_needs]DepotNeed = undefined;
    try std.testing.expectEqual(component, depotNeedsBuf(gs.unit(vehicle).?, &needs)[0].component);
    try std.testing.expect(try queueDepotRepair(&gs, vehicle));
    try std.testing.expect(hasJobForUnit(&gs, vehicle));
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = hq }, component));
}

test "depot refusal for a destroyed-but-intact hull leaves the hull untouched" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 36 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const hq_id = gs.seat();
    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    u.status = .destroyed; // crew killed, hull structure intact: coring rebuilds it

    // Strip every structural component the depot could take.
    for (part_mod.component_keys) |key| while (gs.takeStock(.{ .hq = hq_id }, key, 1)) {};

    try std.testing.expect(!(try queueDepotRepair(&gs, uid)));
    try std.testing.expectEqual(unit_mod.WreckCause.none, u.wreck);
    try std.testing.expectEqual(unit_mod.UnitStatus.destroyed, u.status);
    for (u.slots.items) |s| if (s.class == .structure) {
        try std.testing.expectEqual(unit_mod.PartCondition.ok, s.condition);
    };
}

test "one rule for structural needs: the depot, the demand ledger and the screens read the same list" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 34 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const hq_id = gs.seat();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    // Clear the seeded shelf so the shortfall is real.
    while (gs.takeStock(.{ .hq = hq_id }, "comp_ct", 1)) {}
    while (gs.takeStock(.{ .hq = hq_id }, "comp_torso", 1)) {}

    // An ammo wreck: centre torso and both sides gone,
    // one leg damaged. Damaged structure wants bay time, not a part.
    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    u.markWreckedBy(.ammo);
    u.slots.items[6].condition = .damaged; // ll.structure
    const needs = try depotNeeds(al, u);
    try std.testing.expectEqual(@as(usize, 3), needs.len);
    try std.testing.expectEqualStrings("comp_ct", needs[0].component);
    try std.testing.expectEqualStrings("comp_torso", needs[1].component);
    try std.testing.expectEqualStrings("comp_torso", needs[2].component);

    // The depot refuses for exactly what the ledger shows short.
    try std.testing.expectEqualStrings("comp_ct", depotShortfall(&gs, u).?);
    try std.testing.expect(!(try queueDepotRepair(&gs, uid)));
    var ledger = try componentDemand(al, &gs, hq_id, null);
    try std.testing.expectEqual(@as(usize, 2), ledger.len);
    try std.testing.expectEqual(@as(u32, 1), ledger[0].short); // comp_ct
    try std.testing.expectEqual(@as(u32, 2), ledger[1].short); // comp_torso ×2
    // …and both screens print that ledger: the Market pane and the Forces pane.
    const q = @import("queries.zig");
    const m = try q.market(al, &gs, .all, hq_id);
    try std.testing.expectEqual(@as(usize, 2), m.demand.len);
    try std.testing.expectEqualStrings("comp_ct", m.demand[0].key);
    try std.testing.expectEqual(@as(u32, 2), m.demand[1].short);
    const cd = try q.companyDamage(al, &gs, gs.companyOf(u.force));
    try std.testing.expectEqualStrings("comp_torso", cd.short_key.?);

    // One torso is not enough: the rule counts per key, so two torsos want two.
    try gs.addStock(.{ .hq = hq_id }, "comp_ct", 1);
    try gs.addStock(.{ .hq = hq_id }, "comp_torso", 1);
    try std.testing.expectEqualStrings("comp_torso", depotShortfall(&gs, u).?);
    try std.testing.expect(!(try queueDepotRepair(&gs, uid)));
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(.{ .hq = hq_id }, "comp_ct")); // nothing consumed on refusal
    try gs.addStock(.{ .hq = hq_id }, "comp_torso", 1);
    try std.testing.expect(depotShortfall(&gs, u) == null);
    ledger = try componentDemand(al, &gs, hq_id, null);
    try std.testing.expectEqual(@as(u32, 0), ledger[0].short + ledger[1].short);
    try std.testing.expect(try queueDepotRepair(&gs, uid));
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = hq_id }, "comp_torso"));

    // Scrap wants nothing: no needs, no ledger line, no refusal by parts.
    const junk = try gs.addUnit("SHD-2H");
    gs.unit(junk).?.markWreckedBy(.scrap);
    try std.testing.expectEqual(@as(usize, 0), (try depotNeeds(al, gs.unit(junk).?)).len);
    try std.testing.expectEqual(@as(usize, 0), (try componentDemand(al, &gs, hq_id, null)).len);
}

test "a started fabrication covers a player wreck's demand until its part lands: coming 1, short 0 on the ledger and the Market pane, then on hand" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 36 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const hq_id = gs.seat();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    while (gs.takeStock(.{ .hq = hq_id }, "comp_ct", 1)) {}
    gs.hqs.getPtr(hq_id).?.funds = 5_000_000;

    // A wreck wanting one centre torso, and one centre torso on the bench.
    const uid = try gs.addUnit("SHD-2H");
    gs.unit(uid).?.markWrecked();
    try std.testing.expectEqualStrings("comp_ct", depotShortfall(&gs, gs.unit(uid).?).?);
    _ = try commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_ct", .quantity = 1 } });
    try runDaily(&gs);
    const job = gs.bay_jobs.items[gs.bay_jobs.items.len - 1];
    try std.testing.expect(job.kind == .fabrication and job.started_day != null and gs.clock.day_index < job.done_day.?);
    var ledger = try componentDemand(al, &gs, hq_id, null);
    try std.testing.expectEqual(@as(usize, 1), ledger.len);
    try std.testing.expectEqualStrings("comp_ct", ledger[0].key);
    try std.testing.expectEqual(@as(u32, 0), ledger[0].on_hand);
    try std.testing.expectEqual(@as(u32, 1), ledger[0].coming);
    try std.testing.expectEqual(@as(u32, 0), ledger[0].short);
    const q = @import("queries.zig");
    const m = try q.market(al, &gs, .all, hq_id);
    try std.testing.expectEqual(@as(usize, 1), m.demand.len);
    try std.testing.expectEqualStrings("1", m.demand[0].cells[3]); // on order
    try std.testing.expectEqual(@as(u32, 0), m.demand[0].short);

    // Landed: on the shelf, no longer coming.
    gs.clock.day_index = job.done_day.?;
    try runDaily(&gs);
    ledger = try componentDemand(al, &gs, hq_id, null);
    try std.testing.expectEqual(@as(u32, 1), ledger[0].on_hand);
    try std.testing.expectEqual(@as(u32, 0), ledger[0].coming);
    try std.testing.expectEqual(@as(u32, 0), ledger[0].short);
}

test "one rule for field spares: replace orders what the site's ledger says is short, and the Market shows the same line" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 35 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const hq_id = gs.seat();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });

    // A hull at home with one weapon shot away; the shelf is bare of it.
    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    var key: []const u8 = "";
    for (u.slots.items) |*s| if (s.class == .weapon) {
        s.condition = .destroyed;
        key = s.part_key;
        break;
    };
    while (gs.takeStock(.{ .hq = hq_id }, key, 1)) {}
    const site = spareSiteFor(&gs, u);
    try std.testing.expect(site == .hq);

    var ledger = try spareDemand(al, &gs, site);
    try std.testing.expectEqual(@as(usize, 1), ledger.len);
    try std.testing.expectEqualStrings(key, ledger[0].key);
    try std.testing.expectEqual(@as(u32, 1), ledger[0].short);
    const m = try @import("queries.zig").market(al, &gs, .all, hq_id);
    var seen = false;
    for (m.demand) |d| if (std.mem.eql(u8, d.key, key) and d.short == 1) {
        seen = true;
    };
    try std.testing.expect(seen);

    // Ordering covers it: the ledger says one coming, none short; a second
    // replace has nothing left to order.
    const r = try commands.execute(&gs, .{ .replace_gear = uid });
    try std.testing.expectEqual(@as(u32, 1), r.ordered + r.unsourced);
    ledger = try spareDemand(al, &gs, site);
    if (ledger[0].coming > 0) {
        try std.testing.expectEqual(@as(u32, 0), ledger[0].short);
        const again = try commands.execute(&gs, .{ .replace_gear = uid });
        try std.testing.expectEqual(@as(u32, 0), again.ordered + again.unsourced);
    }
}

/// Destroy the first `n` weapon slots of unit `uid`, the stock their spares
/// sit at bare of each key, and return the first slot's key. For tests.
fn destroyWeaponsForTest(gs: *GameState, uid: types.UnitId, n: usize) ![]const u8 {
    const u = gs.unit(uid).?;
    var key: []const u8 = "";
    var done: usize = 0;
    for (u.slots.items) |*s| if (done < n and s.class == .weapon) {
        s.condition = .destroyed;
        if (done == 0) key = s.part_key;
        done += 1;
        while (gs.takeStock(spareSiteFor(gs, u), s.part_key, 1)) {}
    };
    if (done < n) return error.TestUnexpectedResult;
    return key;
}

test "each site's spares ledger lists only its own outfit's hulls: the player's HQ, and two merc company bases with unequal damage" {
    // docs/p5d-conflict-world-design.md R9b; rules 22, 23, 71.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9401 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .chief_engineer } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    const ids = [2]types.MercCompanyId{ gs.merc_companies.keys()[0], gs.merc_companies.keys()[1] };
    var units: [2]types.UnitId = undefined;
    for (ids, &units) |id, *uid| uid.* = for (gs.units.values()) |u| {
        if (rivals.ownedByMercCompany(u.outfit, id)) break u.id;
    } else return error.TestUnexpectedResult;
    const mine = try gs.addUnit("SHD-2H");
    _ = try destroyWeaponsForTest(&gs, mine, 1);
    _ = try destroyWeaponsForTest(&gs, units[0], 1);
    _ = try destroyWeaponsForTest(&gs, units[1], 2);
    const Want = struct { site: types.Site, need: u32 };
    const wants = [_]Want{
        .{ .site = spareSiteFor(&gs, gs.unit(mine).?), .need = 1 },
        .{ .site = .{ .hq = rivals.mercCompanyBaseHq(&gs, ids[0]).? }, .need = 1 },
        .{ .site = .{ .hq = rivals.mercCompanyBaseHq(&gs, ids[1]).? }, .need = 2 },
    };
    try std.testing.expect(std.meta.eql(wants[0].site, types.Site{ .hq = gs.seat() }));
    for (wants, 0..) |want, i| {
        errdefer std.debug.print("site {d}\n", .{i});
        var need: u32 = 0;
        var short: u32 = 0;
        for (try spareDemand(al, &gs, want.site)) |line| {
            need += line.need;
            short += line.short;
        }
        try std.testing.expectEqual(want.need, need);
        try std.testing.expectEqual(want.need, short);
    }
    // A merc company's own unit's spare site is its base.
    for (ids, units) |id, uid| try std.testing.expect(std.meta.eql(types.Site{ .hq = rivals.mercCompanyBaseHq(&gs, id).? }, spareSiteFor(&gs, gs.unit(uid).?)));
}

test "a keep-stocked line waits a week after the player's failed order of its key, never after a merc company's" {
    // docs/p5d-conflict-world-design.md R9-D4, R9b; rule 3.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9402 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    const base = rivals.mercCompanyBaseHq(&gs, gs.merc_companies.keys()[0]).?;
    while (gs.takeStock(.{ .hq = hq }, "ppc", 1)) {}
    const sp: state_mod.StockPolicy = .{ .hq = hq, .part_key = "ppc", .min = 1, .target = 2 };
    const day = gs.clock.day_index;
    try std.testing.expectEqual(ReorderState.reorders, stockLineState(&gs, sp, day));
    try gs.part_orders.append(gs.allocator(), .{ .dest = .{ .hq = base }, .part_key = "ppc", .quantity = 1, .ordered_day = day, .cost = 0, .status = .failed });
    try std.testing.expectEqual(ReorderState.reorders, stockLineState(&gs, sp, day));
    try gs.part_orders.append(gs.allocator(), .{ .dest = .{ .hq = hq }, .part_key = "ppc", .quantity = 1, .ordered_day = day, .cost = 0, .status = .failed });
    try std.testing.expectEqual(ReorderState.waiting, stockLineState(&gs, sp, day));
}

test "construction projects: paperwork then build, staffing bill rises" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 33 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const hq_id = gs.seat();
    const before = gs.hqs.values()[0].staffRequired().total();

    try startUpgrade(&gs, hq_id, .warehouse);
    try std.testing.expectError(error.ProjectInProgress, startUpgrade(&gs, hq_id, .warehouse));
    const p = gs.hqs.values()[0].projects.items[0];
    try std.testing.expectEqual(@as(u8, 2), p.target_level);

    gs.clock.day_index = p.construction_done_day;
    try runDaily(&gs);
    try std.testing.expectEqual(@as(u8, 2), gs.hqs.values()[0].facilityLevel(.warehouse));
    try std.testing.expect(gs.hqs.values()[0].staffRequired().total() > before);
}

test "tier upgrade: refusals keep the money; a funded field HQ starts the project and pays once" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1230 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const home = gs.seat();
    const home_funds = gs.hqs.getPtr(home).?.funds;
    try std.testing.expectError(commands.Error.MaxLevel, commands.execute(&gs, .{ .upgrade_tier = home })); // already regional
    try std.testing.expectEqual(home_funds, gs.hqs.getPtr(home).?.funds);
    // A firebase with an empty till: refused, nothing debited, no project.
    const home_world = planet_mod.find(gs.hqs.getPtr(home).?.planet_key).?;
    var key: []const u8 = "";
    for (planet_mod.catalog) |*p| if (p != home_world and planet_mod.distanceLy(p, home_world) <= gs.hqs.getPtr(home).?.influenceLy() and key.len == 0) {
        key = p.key;
    };
    const fb = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Firebase", .planet_key = key } })).created_hq;
    gs.hqs.getPtr(fb).?.funds = 0;
    try std.testing.expectError(commands.Error.InsufficientTreasury, commands.execute(&gs, .{ .upgrade_tier = fb }));
    try std.testing.expectEqual(@as(usize, 0), gs.hqs.getPtr(fb).?.projects.items.len);
    // Funded: the project starts and the cost is paid exactly once.
    gs.hqs.getPtr(fb).?.funds = tier_upgrade_cost + 1;
    _ = try commands.execute(&gs, .{ .upgrade_tier = fb });
    try std.testing.expectEqual(@as(types.CBills, 1), gs.hqs.getPtr(fb).?.funds);
    try std.testing.expectEqual(@as(usize, 1), gs.hqs.getPtr(fb).?.projects.items.len);
    try std.testing.expectError(commands.Error.ProjectInProgress, commands.execute(&gs, .{ .upgrade_tier = fb }));
    try std.testing.expectEqual(@as(types.CBills, 1), gs.hqs.getPtr(fb).?.funds);
}

test "components — fabrication is guaranteed, purchase is a roll" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 55 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const hq_id = gs.seat();

    // The guarantee: fabrication always happens, at the premium, over bay
    // time (level-1 bay = 2 slots, so 3 legs take two 8-day rounds).
    const hq_funds_before = gs.hqs.values()[0].funds;
    _ = try commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_leg", .quantity = 3 } });
    try std.testing.expect(gs.hqs.values()[0].funds < hq_funds_before);
    try std.testing.expectError(commands.Error.NotAComponent, commands.execute(&gs, .{
        .fabricate = .{ .hq = hq_id, .part_key = "mlas", .quantity = 1 },
    }));
    _ = try commands.execute(&gs, .{ .advance_days = 17 });
    try std.testing.expectEqual(@as(u32, 1 + 3), gs.stockCount(.{ .hq = hq_id }, "comp_leg")); // 1 seeded

    // Common parts source most months; failures cost nothing. Orders are
    // paid by the HQ treasury.
    const hq_before_order = gs.hqs.values()[0].funds;
    _ = try commands.execute(&gs, .{ .order_part = .{ .part_key = "mlas", .quantity = 2 } });
    const order = gs.part_orders.items[gs.part_orders.items.len - 1];
    if (order.status == .failed) {
        try std.testing.expectEqual(hq_before_order, gs.hqs.values()[0].funds);
    } else {
        try std.testing.expect(gs.hqs.values()[0].funds < hq_before_order);
        _ = try commands.execute(&gs, .{ .advance_days = 12 });
        try std.testing.expectEqual(@as(u32, 2), gs.spareCount("mlas"));
    }
    try std.testing.expectError(commands.Error.UnknownPart, commands.execute(&gs, .{ .order_part = .{ .part_key = "gauss", .quantity = 1 } }));
}

test "construction is paid by the HQ and the back office sets the pace" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 57 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .FS, .profession = .paymaster } });
    const hq_id = gs.seat();
    gs.hqs.values()[0].funds = 5_000_000;

    // Starter HQ staff are real people, posted, and cover the requirement.
    try std.testing.expect(hqStaff(&gs, hq_id, .admin_command).count > 0);
    try std.testing.expect(gs.hqs.values()[0].staff_assigned >= gs.hqs.values()[0].staffRequired().total());

    // Command admins push permits through: strip the office and paperwork
    // slows down; post them back and it recovers.
    const staffed = paperworkDaysFor(&gs, hq_id);
    var pit = gs.people.iterator();
    while (pit.next()) |entry| {
        if (entry.value_ptr.role == .admin_command) entry.value_ptr.posted_hq = .none;
    }
    refreshHqStaffing(&gs);
    const unstaffed = paperworkDaysFor(&gs, hq_id);
    try std.testing.expect(unstaffed > staffed);
    for (0..2) |_| {
        const id = try @import("personnel.zig").recruitGenerated(&gs, .admin_command, gs.homeHqFor(.none), .market);
        _ = try commands.execute(&gs, .{ .post_person = .{ .person = id, .hq = hq_id } });
    }
    try std.testing.expect(paperworkDaysFor(&gs, hq_id) < unstaffed);

    // Upgrade the mess: paid now from HQ funds, lands after its span.
    _ = try commands.execute(&gs, .{ .upgrade_facility = .{ .hq = hq_id, .kind = .mess } });
    try std.testing.expect(gs.hqs.values()[0].funds < 5_000_000);
    try std.testing.expectError(commands.Error.ProjectInProgress, commands.execute(&gs, .{ .upgrade_facility = .{ .hq = hq_id, .kind = .mess } }));
    const p = gs.hqs.values()[0].projects.items[0];
    _ = try commands.execute(&gs, .{ .advance_days = p.construction_done_day - gs.clock.day_index + 1 });
    try std.testing.expectEqual(@as(u8, 2), gs.hqs.values()[0].facilityLevel(.mess));
}

test "the staffing refresh derives every HQ's count from its own outfit's postings: a person of another outfit counts for none, and a lost admin's desk stands empty" {
    // docs/p5d-conflict-world-design.md R6b-D2; ARCHITECTURE.md §5
    // "Ownership". The seeded companies' base HQs are staffed by their own
    // admins.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 58 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .FS, .profession = .paymaster } });
    const seat = gs.seat();
    const company = gs.merc_companies.keys()[0];
    const base = rivals.mercCompanyBaseHq(&gs, company).?;
    const full = gs.hqs.getPtr(base).?.staffRequired().total();
    try std.testing.expect(full > 0);
    try std.testing.expectEqual(full, gs.hqs.getPtr(base).?.staff_assigned);
    // A stale stored count is overwritten for every HQ, the base included.
    gs.hqs.getPtr(base).?.staff_assigned = std.math.maxInt(u32);
    gs.hqs.getPtr(seat).?.staff_assigned = 0;
    refreshHqStaffing(&gs);
    try std.testing.expectEqual(full, gs.hqs.getPtr(base).?.staff_assigned);
    const staffed = gs.hqs.getPtr(seat).?.staff_assigned;
    try std.testing.expect(staffed > 0);
    // A corrupt save's postings across owners, both ways: the refresh, which
    // runs before load validation refuses them, counts neither.
    const player_admin = for (gs.people.values()) |*p| {
        if (p.ownedByPlayer() and p.status == .active and p.posted_hq == seat) break p;
    } else return error.TestUnexpectedResult;
    const npc_admin = for (gs.people.values()) |*p| {
        if (!p.ownedByPlayer() and p.status == .active and p.posted_hq == base) break p;
    } else return error.TestUnexpectedResult;
    player_admin.posted_hq = base;
    npc_admin.posted_hq = seat;
    refreshHqStaffing(&gs);
    try std.testing.expectEqual(full - 1, gs.hqs.getPtr(base).?.staff_assigned);
    try std.testing.expectEqual(staffed - 1, gs.hqs.getPtr(seat).?.staff_assigned);
    // An admin who dies leaves the desk empty until the next monthly pass.
    player_admin.posted_hq = seat;
    npc_admin.posted_hq = base;
    _ = try @import("personnel.zig").depart(&gs, npc_admin.id, .kia, 0, "");
    try std.testing.expectEqual(full - 1, gs.hqs.getPtr(base).?.staff_assigned);
    try std.testing.expectEqual(staffed, gs.hqs.getPtr(seat).?.staff_assigned);
}

test "one HQ, one company — the second needs a second regional HQ" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 81 });
    defer gs.deinit();
    // A Combine commander: every DC world is within reach of Zebebelgenubi
    // and none within reach of Callison, whichever world the HQ landed on.
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .DC, .profession = .paymaster } });
    const home = gs.seat();

    const alpha = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    try std.testing.expectEqual(home, gs.force(alpha).?.supplying_hq);
    try std.testing.expectError(commands.Error.CapacityFull, commands.execute(&gs, .{ .new_company = "Bravo" }));

    // Found a field HQ on a reachable world: a forward base that hosts one
    // company as it stands, and only one.
    gs.funds = 20_000_000;
    try std.testing.expectError(commands.Error.NotReachable, commands.execute(&gs, .{ .found_hq = .{ .name = "Far", .planet_key = "callison" } }));
    const fb = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Firebase", .planet_key = "zebebelgenubi" } })).created_hq;
    const bravo = (try commands.execute(&gs, .{ .new_company_at = .{ .name = "Bravo", .hq = fb } })).created_force;
    try std.testing.expectEqual(fb, gs.force(bravo).?.supplying_hq);
    try std.testing.expectError(commands.Error.CapacityFull, commands.execute(&gs, .{ .new_company_at = .{ .name = "Charlie", .hq = fb } }));

    // Fund it (the courier takes as long as the jumps take), upgrade it to
    // regional, wait out the build: still one company, now with full service.
    _ = try commands.execute(&gs, .{ .transfer = .{ .from = .outfit, .to = .{ .hq = fb }, .amount = 4_000_000 } });
    while (gs.fund_couriers.items.len > 0) _ = try commands.execute(&gs, .{ .advance_days = 5 });
    _ = try commands.execute(&gs, .{ .upgrade_tier = fb });
    const p = gs.hqs.getPtr(fb).?.projects.items[0];
    _ = try commands.execute(&gs, .{ .advance_days = p.construction_done_day - gs.clock.day_index + 1 });
    try std.testing.expectEqual(hq_mod.HqTier.regional, gs.hqs.getPtr(fb).?.tier);
    _ = try commands.execute(&gs, .{ .autostaff = fb });
    try std.testing.expectError(commands.Error.CapacityFull, commands.execute(&gs, .{ .new_company_at = .{ .name = "Charlie", .hq = fb } }));

    // Link the two: shipments between them ride the link and count against it.
    _ = try commands.execute(&gs, .{ .link = .{ .a = home, .b = fb, .level = 1 } });
    try std.testing.expectEqual(@as(usize, 1), gs.hq_links.items.len);
    gs.hqs.values()[0].funds = 10_000_000;
    try gs.addStock(.{ .hq = home }, "armor", 60);
    _ = try commands.execute(&gs, .{ .ship_stock = .{ .part_key = "armor", .quantity = 30, .from = .{ .hq = home }, .to = .{ .hq = fb } } });
    // C15a: when the direct link is saturated, the router falls back to capped charter
    // (D2: 20t ≤ linkTonsPerWeek(1)=40t), so the shipment now succeeds via charter
    // rather than returning ThroughputExceeded (old BFS behaviour, A15 regression).
    _ = try commands.execute(&gs, .{
        .ship_stock = .{ .part_key = "armor", .quantity = 20, .from = .{ .hq = home }, .to = .{ .hq = fb } },
    });

    // Transfer a mek Alpha → Bravo: different worlds, so it ships.
    const alpha_lance = gs.force(gs.force(alpha).?.children.items[0]).?;
    const uid = alpha_lance.units.items[0];
    _ = try commands.execute(&gs, .{ .transfer_unit = .{ .unit = uid, .to_company = bravo } });
    try std.testing.expectEqual(unit_mod.UnitStatus.in_transit, gs.unit(uid).?.status);
    _ = try commands.execute(&gs, .{ .advance_days = 40 });
    try std.testing.expectEqual(bravo, gs.companyOf(gs.unit(uid).?.force));
    try std.testing.expect(gs.unit(uid).?.tech == .none); // needs a Bravo tech
}

test "a world only another outfit's contracts touched is not reachable for founding, and the refusal changes nothing" {
    // ARCHITECTURE.md §5 "Ownership": another outfit's contract is not the
    // player's history, so it opens no world (`reachable`,
    // `GameState.contractOwnedByPlayer`). A Combine commander: Callison is
    // out of every band, as in the test above.
    const digest = @import("digest.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 81 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .DC, .profession = .paymaster } });
    gs.funds = 20_000_000;
    const fc = try @import("campaign_scripts.zig").ForeignContractsForTest.insert(&gs, "callison", .none, .defender);
    const before = digest.stateHash(&gs);
    try std.testing.expectError(commands.Error.NotReachable, commands.execute(&gs, .{ .found_hq = .{ .name = "Far", .planet_key = "callison" } }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    // The same closed contract as the player's (its company disbanded, so
    // `.none`) opens the world.
    gs.contracts.getPtr(fc.id(.closed)).?.assigned_company = .none;
    _ = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Far", .planet_key = "callison" } })).created_hq;
}

test "depot work happens at the hull's home HQ — its components, its bay — not the outfit's first one" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 97 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const home = gs.seat();
    // A second HQ in the home ring, raised to regional with a staffed bay.
    const home_world = planet_mod.find(gs.hqs.getPtr(home).?.planet_key).?;
    var key: []const u8 = "";
    for (planet_mod.catalog) |*p| if (p != home_world and planet_mod.distanceLy(p, home_world) <= gs.hqs.getPtr(home).?.influenceLy() and key.len == 0) {
        key = p.key;
    };
    const fb = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Firebase", .planet_key = key } })).created_hq;
    {
        const h = gs.hqs.getPtr(fb).?;
        h.tier = .regional;
        try h.facilities.append(gs.allocator(), .{ .kind = .mek_bay, .level = 1 });
        h.staff_assigned = 999; // fully staffed, so the bay counts (and hosts four lances)
    }
    const co = (try commands.execute(&gs, .{ .new_company_at = .{ .name = "Bravo", .hq = fb } })).created_force;
    try std.testing.expectEqual(fb, gs.homeHqFor(co));

    // One of Bravo's meks loses a side torso.
    var uid: types.UnitId = .none;
    var it = gs.units.iterator();
    while (it.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == co) {
        for (e.value_ptr.slots.items) |*s| if (s.class == .structure and std.mem.startsWith(u8, s.slot_key, "lt.")) {
            s.condition = .destroyed;
            uid = e.value_ptr.id;
            break;
        };
        if (uid != .none) break;
    };
    try std.testing.expect(uid != .none);

    // The torso assembly sits in Bravo's own depot; the first HQ has none.
    const torso = part_mod.componentFor("lt.structure", gs.unit(uid).?.chassis_key); // by weight class
    _ = gs.takeStock(.{ .hq = home }, torso, gs.stockCount(.{ .hq = home }, torso));
    _ = gs.takeStock(.{ .hq = fb }, torso, gs.stockCount(.{ .hq = fb }, torso));
    try gs.addStock(.{ .hq = fb }, torso, 1);
    _ = try commands.execute(&gs, .{ .depot = uid });
    try std.testing.expect(hasJobForUnit(&gs, uid));
    for (gs.bay_jobs.items) |j| if (j.unit == uid) try std.testing.expectEqual(fb, j.hq);
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = fb }, torso));
}

test "a wreck is rebuilt in the depot — a component and bay time — and comes back ready" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 95 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    const home = gs.seat();
    gs.hqs.getPtr(home).?.staff_assigned = 999;
    var uid: types.UnitId = .none;
    var uit = gs.units.iterator();
    while (uit.next()) |e| if (e.value_ptr.kind == .mek and gs.companyOf(e.value_ptr.force) == co) {
        uid = e.value_ptr.id;
        break;
    };
    const u = gs.unit(uid).?;
    // Killed in action: destroyed, centre torso gone; a damaged ammo bin on top.
    u.markWrecked();
    for (u.slots.items) |*s| if (s.class == .ammo) {
        s.condition = .damaged;
        break;
    };
    try std.testing.expect(u.needsDepot());
    var ct_destroyed = false;
    for (u.slots.items) |s| if (std.mem.startsWith(u8, s.slot_key, "ct.") and s.class == .structure and s.condition == .destroyed) {
        ct_destroyed = true;
    };
    try std.testing.expect(ct_destroyed);

    // No centre torso on the shelf: the depot asks for it; with one, it queues.
    const ct = part_mod.componentFor("ct.structure", u.chassis_key); // by weight class
    _ = gs.takeStock(.{ .hq = home }, ct, gs.stockCount(.{ .hq = home }, ct));
    try std.testing.expectError(commands.Error.MissingComponents, commands.execute(&gs, .{ .depot = uid }));
    try gs.addStock(.{ .hq = home }, ct, 1);
    _ = try commands.execute(&gs, .{ .depot = uid });
    try std.testing.expect(hasJobForUnit(&gs, uid));
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = home }, ct));
    // Bay time passes (a failed check redoes the work); the wreck is a hull again.
    var days: u32 = 0;
    while (hasJobForUnit(&gs, uid) and days < 300) : (days += 1) {
        try runDaily(&gs);
        gs.clock.day_index += 1;
    }
    try std.testing.expect(!hasJobForUnit(&gs, uid));
    try std.testing.expectEqual(unit_mod.UnitStatus.ready, gs.unit(uid).?.status);
    try std.testing.expect(!gs.unit(uid).?.needsDepot());

    // A wreck from an older save — destroyed, structure untouched — gets its wreck on the way in.
    const legacy = try gs.addUnit("LCT-1V");
    gs.unit(legacy).?.status = .destroyed;
    try std.testing.expect(gs.unit(legacy).?.needsDepot());
    try gs.addStock(.{ .hq = home }, "comp_ct_l", 1); // a Locust's centre torso is a light assembly
    _ = try commands.execute(&gs, .{ .depot = legacy });
    try std.testing.expect(hasJobForUnit(&gs, legacy));
    try std.testing.expectEqual(@as(u32, 0), gs.stockCount(.{ .hq = home }, "comp_ct_l"));
}

test "how a hull died decides the rebuild — engine kills cost an engine, scrap only strips" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1202 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const home = gs.seat();
    gs.hqs.getPtr(home).?.staff_assigned = 999;

    // An ammunition explosion guts both side torsos and needs an engine.
    const boom = try gs.addUnit("SHD-2H");
    gs.unit(boom).?.markWreckedBy(.ammo);
    var torsos: u32 = 0;
    for (gs.unit(boom).?.slots.items) |s| if (s.class == .structure and s.condition == .destroyed) {
        torsos += 1;
    };
    try std.testing.expectEqual(@as(u32, 3), torsos); // ct + lt + rt
    // TechManual engine price for the Shadow Hawk (55 t, walk 5 → 275).
    try std.testing.expectEqual(@as(types.CBills, 5_000 * 275 * 55 / 75), engineCharge(gs.unit(boom).?));
    try gs.addStock(.{ .hq = home }, "comp_ct", 1);
    try gs.addStock(.{ .hq = home }, "comp_torso", 2);
    _ = try commands.execute(&gs, .{ .depot = boom });
    var job_cost: types.CBills = 0;
    var job_days: u32 = 0;
    for (gs.bay_jobs.items) |j| if (j.unit == boom) {
        job_cost = j.cost;
        job_days = j.duration_days;
    };
    try std.testing.expect(job_cost >= engineCharge(gs.unit(boom).?));
    try std.testing.expect(job_days >= tuning.loss.engine_rebuild_days);
    try std.testing.expect(rebuildEstimate(&gs, gs.unit(boom).?) != null);

    // Scrap is refused by the depot and priced as parts.
    const junk = try gs.addUnit("SHD-2H");
    gs.unit(junk).?.markWreckedBy(.scrap);
    gs.unit(junk).?.armor_pct = 50;
    try std.testing.expectError(commands.Error.WrittenOff, commands.execute(&gs, .{ .depot = junk }));
    try std.testing.expect(rebuildEstimate(&gs, gs.unit(junk).?) == null);
    try std.testing.expect(beyondEconomicalRepair(&gs, gs.unit(junk).?));
    try std.testing.expect(try market_mod.unitSaleValue(std.testing.allocator, gs.unit(junk).?) > 0); // the guns are still worth something

    // Stripping crates the guns and the armour left on it, and the hull is gone.
    const ac5_before = gs.stockCount(.{ .hq = home }, "ac5");
    const armor_before = gs.stockCount(.{ .hq = home }, "armor");
    const ct_before = gs.stockCount(.{ .hq = home }, "comp_ct");
    _ = try commands.execute(&gs, .{ .strip_unit = junk });
    try std.testing.expect(gs.unit(junk) == null);
    try std.testing.expectEqual(ac5_before + 1, gs.stockCount(.{ .hq = home }, "ac5"));
    try std.testing.expect(gs.stockCount(.{ .hq = home }, "armor") > armor_before);
    try std.testing.expectEqual(ct_before, gs.stockCount(.{ .hq = home }, "comp_ct")); // scrap has no structure left
}

test "a strip that fails at any allocation leaves the campaign unchanged, and the strip that succeeds crates every part and writes its line" {
    // Rules 11, 12, 69: the crates, the removal and the `[strip]` line land
    // together or not at all (`held_hulls.prepareStrip` / `commitStrip`).
    const digest = @import("digest.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 6011 });
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const home = gs.seat();
    const uid = try gs.addUnit("SHD-2H");
    gs.unit(uid).?.markWreckedBy(.scrap);
    gs.unit(uid).?.armor_pct = 50;
    // The shelf holds none of what the strip crates, so every crate is a
    // new stock key.
    const lines = try market_mod.stripParts(std.testing.allocator, gs.unit(uid).?);
    defer std.testing.allocator.free(lines);
    try std.testing.expect(lines.len >= 2);
    for (lines) |l| _ = gs.stockMap(.{ .hq = home }).?.orderedRemove(l.key);
    const logs = gs.event_log.items.len;
    // A full log, so the line's slot is a fresh allocation; no arena
    // headroom, and no arena node grows in place, so each allocation past a
    // node's room reaches the failing allocator in turn.
    gs.event_log.shrinkAndFree(gs.allocator(), logs);
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    var index: usize = 0;
    while (true) : (index += 1) {
        const before = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = index, .resize_fail_index = 0 });
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, .{ .strip_unit = uid });
        gs.arena.child_allocator = outer.allocator();
        if (result) |_| break else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
        }
    }
    try std.testing.expect(index > 0);
    try std.testing.expect(gs.unit(uid) == null);
    for (lines) |l| try std.testing.expectEqual(l.qty, gs.stockCount(.{ .hq = home }, l.key));
    try std.testing.expectEqual(logs + 1, gs.event_log.items.len);
    try std.testing.expect(std.mem.indexOf(u8, gs.event_log.items[logs].text, "[strip] SHD-2H") != null);
}

test "heavy assemblies need a level-2 bay, assault ones a level-3 bay at a regional HQ" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 1208 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const hq_id = gs.seat();
    const h = gs.hqs.getPtr(hq_id).?;
    h.staff_assigned = 999;
    h.funds = 50_000_000;
    const bay = for (h.facilities.items) |*f| {
        if (f.kind == .mek_bay) break f;
    } else return error.TestUnexpectedResult;
    bay.level = 1;
    _ = try commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_ct_l", .quantity = 1 } });
    _ = try commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_ct", .quantity = 1 } });
    try std.testing.expectError(commands.Error.BayTooSmall, commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_ct_h", .quantity = 1 } }));
    bay.level = 2;
    _ = try commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_ct_h", .quantity = 1 } });
    try std.testing.expectError(commands.Error.BayTooSmall, commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_ct_a", .quantity = 1 } }));
    bay.level = 3;
    _ = try commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_ct_a", .quantity = 1 } });
    // A field HQ never builds assault assemblies, whatever its bay.
    h.tier = .field;
    try std.testing.expect(!canFabricate(&gs, hq_id, "comp_ct_a"));
    try std.testing.expect(canFabricate(&gs, hq_id, "comp_ct_h"));
}

test "an upgrade the HQ cannot afford is refused before a C-bill moves, from the same rule the screen dims on" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 909 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    gs.hqs.getPtr(hq).?.funds = 1;
    try std.testing.expectEqual(UpgradeBlock.funds_short, upgradeBlock(&gs, hq, .mess).?);
    try std.testing.expectError(commands.Error.InsufficientTreasury, commands.execute(&gs, .{ .upgrade_facility = .{ .hq = hq, .kind = .mess } }));
    try std.testing.expectEqual(@as(types.CBills, 1), gs.hqs.getPtr(hq).?.funds);
    gs.hqs.getPtr(hq).?.funds = 50_000_000;
    try std.testing.expect(upgradeBlock(&gs, hq, .mess) == null);
    _ = try commands.execute(&gs, .{ .upgrade_facility = .{ .hq = hq, .kind = .mess } });
    try std.testing.expectEqual(UpgradeBlock.in_progress, upgradeBlock(&gs, hq, .mess).?);
}

test "selling an HQ redirects its in-flight courier to the outfit treasury, not into the void" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 91 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .DC, .profession = .paymaster } });
    gs.funds = 20_000_000;
    const far = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Far", .planet_key = "zebebelgenubi" } })).created_hq;
    _ = try commands.execute(&gs, .{ .transfer = .{ .from = .outfit, .to = .{ .hq = far }, .amount = 1_000_000 } });
    try std.testing.expectEqual(@as(usize, 1), gs.fund_couriers.items.len);
    const eta = gs.fund_couriers.items[0].eta_day;
    try std.testing.expect(eta > gs.clock.day_index);

    // Sell Far before the courier lands: the money must not vanish.
    _ = try commands.execute(&gs, .{ .sell_hq = far });
    try std.testing.expectEqual(@as(usize, 1), gs.fund_couriers.items.len);
    try std.testing.expectEqual(state_mod.Treasury.outfit, gs.fund_couriers.items[0].to);
    try std.testing.expectEqual(@as(types.CBills, 1_000_000), gs.fund_couriers.items[0].amount);
    const funds_after_sale = gs.funds;

    const ledger_before = gs.ledger.transactions.items.len;
    while (gs.clock.day_index < eta) _ = try commands.execute(&gs, .{ .advance_days = 1 });
    try std.testing.expectEqual(@as(usize, 0), gs.fund_couriers.items.len);
    try std.testing.expectEqual(funds_after_sale + 1_000_000, gs.funds);

    var found = false;
    for (gs.ledger.transactions.items[ledger_before..]) |t| if (t.category == .fund_transfer and t.amount == 1_000_000) {
        found = true;
    };
    try std.testing.expect(found);
}

test "selling an HQ resets a repairing hull instead of leaving it stuck" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 91 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .DC, .profession = .paymaster } });
    gs.funds = 20_000_000;
    const far = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Far", .planet_key = "zebebelgenubi" } })).created_hq;

    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    u.status = .repairing;
    try gs.bay_jobs.append(gs.allocator(), .{
        .hq = far,
        .kind = .depot_repair,
        .unit = uid,
        .duration_days = 10,
        .queued_day = gs.clock.day_index,
    });

    _ = try commands.execute(&gs, .{ .sell_hq = far });
    try std.testing.expectEqual(unit_mod.UnitStatus.damaged, u.status);
}

test "selling an HQ resets a refitting hull instead of leaving it stuck" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 91 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .DC, .profession = .paymaster } });
    gs.funds = 20_000_000;
    const far = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Far", .planet_key = "zebebelgenubi" } })).created_hq;

    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    u.status = .refitting;
    try gs.bay_jobs.append(gs.allocator(), .{
        .hq = far,
        .kind = .refit,
        .unit = uid,
        .duration_days = 10,
        .queued_day = gs.clock.day_index,
    });

    _ = try commands.execute(&gs, .{ .sell_hq = far });
    try std.testing.expectEqual(unit_mod.UnitStatus.ready, u.status);
}

test "execFoundHq returns the HqId of the newly created HQ" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 93 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const count_before = gs.hqs.count();
    const r = try commands.execute(&gs, .{ .found_hq = .{ .name = "Far Base", .planet_key = "galatea" } });
    // The returned id is non-none and keys the new HQ entry.
    try std.testing.expect(r.created_hq != .none);
    try std.testing.expectEqual(count_before + 1, gs.hqs.count());
    try std.testing.expect(gs.hqs.contains(r.created_hq));
}

test "a failed foundHq leaves state unchanged" {
    const digest = @import("digest.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 92 });
    _ = try founding.createCommander(&gs, "T", .LC, .line_officer);

    const before = digest.stateHash(&gs);

    // Block every further allocation. prepareHq's first allocation (the
    // HQ name dupe) must fail before anything commits.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, foundHq(&gs, "Far", "alkaid"));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "upgradeTier leaves the HQ, its projects, the log and the ledger unchanged when an allocation fails" {
    const digest = @import("digest.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 1230 });
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const home = gs.seat();
    const home_world = planet_mod.find(gs.hqs.getPtr(home).?.planet_key).?;
    var key: []const u8 = "";
    for (planet_mod.catalog) |*p| if (p != home_world and planet_mod.distanceLy(p, home_world) <= gs.hqs.getPtr(home).?.influenceLy() and key.len == 0) {
        key = p.key;
    };
    const fb = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Firebase", .planet_key = key } })).created_hq;
    gs.hqs.getPtr(fb).?.funds = tier_upgrade_cost + 1;

    const before = digest.stateHash(&gs);

    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, commands.execute(&gs, .{ .upgrade_tier = fb }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
}

test "a due depot-repair bay job is unchanged — no RNG consumed, no treasury debit — when the first allocation fails" {
    const digest = @import("digest.zig");

    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 5050 });
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    gs.hqs.getPtr(hq).?.funds = 5_000_000;
    const uid = try gs.addUnit("LCT-1V");
    gs.unit(uid).?.status = .repairing;

    // Plant a depot-repair job that is due today (day 0).
    try gs.bay_jobs.append(gs.allocator(), .{
        .hq = hq,
        .kind = .depot_repair,
        .unit = uid,
        .duration_days = 0,
        .queued_day = 0,
        .started_day = 0,
        .done_day = 0,
        .cost = 10_000,
    });
    // The log starts empty so the first reservation is a fresh allocation;
    // growing existing storage through an arena with no nodes is not a
    // failure path.
    gs.event_log.clearAndFree(gs.allocator());

    const before = digest.stateHash(&gs);
    const unit_status_before = gs.unit(uid).?.status;
    const funds_before = gs.hqs.getPtr(hq).?.funds;

    // Block all further allocations: reserveLog(n_logs) — the first call inside
    // completeJob — fails before rollRepair ever runs (no RNG consumed).
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, runDaily(&gs));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(@as(usize, 1), gs.bay_jobs.items.len);
    try std.testing.expectEqual(unit_status_before, gs.unit(uid).?.status);
    try std.testing.expectEqual(funds_before, gs.hqs.getPtr(hq).?.funds);
}

test "admin-desk hiring-split owner and consumers agree" {
    // `staffHqToRequirement`, `createCommander` and `backOffice` all read
    // `StaffRequirement.hiringPlan`; this test verifies agreement between the
    // owner and each consumer for admin_logistics and admin_transport (rule 20).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 901 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const hq_id = gs.seat();
    const req = gs.hqs.getPtr(hq_id).?.staffRequired();
    const plan = req.hiringPlan();

    // Locate the logistics and transport entries in the owner.
    var owner_logistics: u32 = 0;
    var owner_transport: u32 = 0;
    for (plan) |e| {
        if (e.role == .admin_logistics) owner_logistics = e.need;
        if (e.role == .admin_transport) owner_transport = e.need;
    }
    // The split must partition logistics exactly.
    try std.testing.expectEqual(req.logistics / 2, owner_logistics);
    try std.testing.expectEqual(req.logistics - req.logistics / 2, owner_transport);

    // staffHqToRequirement fills to the same counts.
    _ = try staffHqToRequirement(&gs, hq_id);
    const staffed_log = hqStaff(&gs, hq_id, .admin_logistics).count;
    const staffed_tpt = hqStaff(&gs, hq_id, .admin_transport).count;
    try std.testing.expectEqual(owner_logistics, staffed_log);
    try std.testing.expectEqual(owner_transport, staffed_tpt);

    // createCommander produced the same split for the founding HQ.
    const alloc = std.testing.allocator;
    const rows = try @import("queries.zig").backOffice(alloc, &gs, hq_id);
    defer alloc.free(rows);
    var view_logistics: u32 = 0;
    var view_transport: u32 = 0;
    for (rows) |row| {
        if (row.role == .admin_logistics) view_logistics = row.need;
        if (row.role == .admin_transport) view_transport = row.need;
    }
    try std.testing.expectEqual(owner_logistics, view_logistics);
    try std.testing.expectEqual(owner_transport, view_transport);
}

test "hqSaleQuote value equals what sellHq credits to the outfit" {
    // The quote and the commit both call `market.hqSaleProceeds`; this test
    // verifies agreement between the two consumers (rules 20, 26).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 902 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const home = gs.seat();
    gs.hqs.getPtr(home).?.funds = 5_000_000;
    // Found a second HQ so home is not the last and can be sold.
    const home_world = @import("../domain/planet.zig").find(gs.hqs.getPtr(home).?.planet_key).?;
    var far_key: []const u8 = "";
    for (@import("../domain/planet.zig").catalog) |*p| {
        if (p != home_world and far_key.len == 0) far_key = p.key;
    }
    const second = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Second", .planet_key = far_key } })).created_hq;

    // Quote before selling.
    const quote = @import("queries.zig").hqSaleQuote(&gs, second).?;

    // Sell: the outfit funds rise by exactly the quoted value.
    const outfit_before = gs.funds;
    try sellHq(&gs, second);
    const outfit_after = gs.funds;
    try std.testing.expectEqual(quote.value, outfit_after - outfit_before);
}

test "bay-job injure-branch: when the bay accident fires the injury is atomically committed" {
    // Scan seeds until one produces a completed depot-repair with a bay accident
    // (roll2d6(.medical) == 2 in the commit tail).  With ≈2.8% per-seed odds,
    // 500 seeds reliably yields several hits.  For each hit verify:
    //   - the job is gone (the repair completed)
    //   - the tech is wounded and their injuries list is non-empty
    //   - status and list are consistent (no partial injury state)
    const crew_m = @import("crew.zig");
    var found: bool = false;
    for (5051..5551) |seed_val| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = @intCast(seed_val) });
        defer gs.deinit();
        _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
        const hq2 = gs.seat();
        gs.hqs.getPtr(hq2).?.funds = 5_000_000;
        const uid2 = try gs.addUnit("LCT-1V");
        gs.unit(uid2).?.status = .repairing;
        const tech_id = try gs.hirePerson("Ace", "Wrench", .tech_mek);
        try crew_m.assignSlot(&gs, uid2, .tech, tech_id);
        try gs.bay_jobs.append(gs.allocator(), .{
            .hq = hq2,
            .kind = .depot_repair,
            .unit = uid2,
            .duration_days = 0,
            .queued_day = 0,
            .started_day = 0,
            .done_day = 0,
            .cost = 0,
        });

        const jobs_before = gs.bay_jobs.items.len;
        try runDaily(&gs);

        const job_done = gs.bay_jobs.items.len < jobs_before;
        const tech = gs.person(tech_id).?;
        if (job_done and tech.status == .wounded) {
            // Bay accident fired and injury was committed.
            // Verify atomicity: status and injuries list are both present.
            try std.testing.expect(tech.injuries.items.len > 0);
            // wound_heal_day is null: the medbay has not triaged yet.
            try std.testing.expectEqual(@as(?u32, null), tech.wound_heal_day);
            found = true;
            break;
        }
    }
    // The seed range must contain at least one hit.
    try std.testing.expect(found);
}

test "slotNeedsComponent and slotNeedsSpare: one rule for the depot vs field ledger" {
    // slotNeedsComponent: destroyed/missing structure — depot work only
    const struct_destroyed = unit_mod.PartSlot{ .slot_key = "ct.structure", .part_key = "comp_ct", .class = .structure, .condition = .destroyed };
    const struct_damaged = unit_mod.PartSlot{ .slot_key = "ct.structure", .part_key = "comp_ct", .class = .structure, .condition = .damaged };
    const weap_destroyed = unit_mod.PartSlot{ .slot_key = "ra.er_ppc", .part_key = "er_ppc", .class = .weapon, .condition = .destroyed };
    try std.testing.expect(slotNeedsComponent(struct_destroyed));
    try std.testing.expect(!slotNeedsComponent(struct_damaged)); // damaged structure is bay time only
    try std.testing.expect(!slotNeedsComponent(weap_destroyed)); // weapons go to field spares
    // slotNeedsSpare: destroyed/missing non-structure (field tier)
    try std.testing.expect(slotNeedsSpare(weap_destroyed));
    try std.testing.expect(!slotNeedsSpare(struct_destroyed)); // structure goes to depot
    // Consumer agreement: depotNeedsBuf counts the same slots slotNeedsComponent names.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 101 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    u.markWreckedBy(.ammo);
    var buf: [max_depot_needs]DepotNeed = undefined;
    const needs = depotNeedsBuf(u, &buf);
    var manual: usize = 0;
    for (u.slots.items) |s| if (slotNeedsComponent(s)) {
        manual += 1;
    };
    try std.testing.expectEqual(manual, needs.len);
}

test "comingToSite for a company site matches inbound the supply tick and plan pane read" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 202 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    const hq_id = gs.seat();
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    // Simulate an in-flight part order destined for the company.
    const key = "provisions";
    try gs.part_orders.append(gs.allocator(), .{
        .dest = .{ .company = co },
        .part_key = key,
        .quantity = 5,
        .ordered_day = 0,
        .eta_day = null,
        .status = .in_transit,
        .cost = 0,
    });
    const site: types.Site = .{ .company = co };
    const via_site = comingToSite(&gs, site, key);
    const via_hq = comingToSite(&gs, .{ .hq = hq_id }, key);
    try std.testing.expectEqual(@as(u32, 5), via_site);
    try std.testing.expectEqual(@as(u32, 0), via_hq); // bound for company, not HQ
}

test "reorder state: a line under min with a recent failed order waits, not reorders; tick agrees" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 303 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const hq_id = gs.seat();
    gs.hqs.getPtr(hq_id).?.funds = 5_000_000;
    // A stock policy for a part we have none of (under min).
    const key = "armor";
    try gs.stock_policies.append(gs.allocator(), .{ .hq = hq_id, .part_key = key, .min = 10, .target = 20 });
    while (gs.takeStock(.{ .hq = hq_id }, key, 1)) {}
    const sp = gs.stock_policies.items[gs.stock_policies.items.len - 1];
    const today: u32 = gs.clock.day_index;
    // No failed order yet: line should reorder.
    try std.testing.expectEqual(ReorderState.reorders, stockLineState(&gs, sp, today));
    // Inject a failed order within 7 days.
    try gs.part_orders.append(gs.allocator(), .{
        .dest = .{ .hq = hq_id },
        .part_key = key,
        .quantity = 10,
        .ordered_day = today,
        .eta_day = null,
        .status = .failed,
        .cost = 0,
    });
    try std.testing.expectEqual(ReorderState.waiting, stockLineState(&gs, sp, today));
    // A coming (in-transit) order overrides the failed one.
    try gs.part_orders.append(gs.allocator(), .{
        .dest = .{ .hq = hq_id },
        .part_key = key,
        .quantity = 10,
        .ordered_day = today,
        .eta_day = null,
        .status = .in_transit,
        .cost = 0,
    });
    try std.testing.expectEqual(ReorderState.coming, stockLineState(&gs, sp, today));
    // After clearing orders: above min → stocked.
    gs.part_orders.clearRetainingCapacity();
    try gs.addStock(.{ .hq = hq_id }, key, 10);
    try std.testing.expectEqual(ReorderState.stocked, stockLineState(&gs, sp, today));
}

test "fabricate over fab_max_qty is refused before any mutation (rule 13)" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 77 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const hq_id = gs.seat();
    const funds_before = gs.hqs.values()[0].funds;
    const jobs_before = gs.bay_jobs.items.len;
    const over_cap: u32 = tuning.market.fab_max_qty + 1;
    try std.testing.expectError(error.TooManyFabricated, commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_leg", .quantity = over_cap } }));
    try std.testing.expectEqual(funds_before, gs.hqs.values()[0].funds);
    try std.testing.expectEqual(jobs_before, gs.bay_jobs.items.len);
}

test "hqStaff counts staff posted at that HQ only — the other HQ gets no benefit (C10-F hq_ops, rule 71)" {
    // Asymmetric two-HQ: command admins only at the second HQ.
    // hqStaff(plain, admin_command) = 0; hqStaff(second, admin_command) > 0.
    // Uses foundHq (no createCommander) so no staff is auto-posted at startup.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 9901 });
    defer gs.deinit();
    const plain = try founding.foundHq(&gs, "Plain", .regional, "galatea");
    const second = try founding.foundHq(&gs, "Second", .regional, "alkaid");
    gs.hqs.getPtr(plain).?.staff_assigned = 999;
    gs.hqs.getPtr(second).?.staff_assigned = 999;
    // Hire an admin_command and post them to the second HQ.
    const admin = try gs.hirePerson("A", "Dmin", .admin_command);
    gs.person(admin).?.posted_hq = second;
    // Plain has zero command admins; second has one.
    try std.testing.expectEqual(@as(u32, 0), hqStaff(&gs, plain, .admin_command).count);
    try std.testing.expectEqual(@as(u32, 1), hqStaff(&gs, second, .admin_command).count);
}

test "depotHqFor is the one owner of which HQ a hull's components must sit at" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7001 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const seat = gs.seat();
    // Pool unit (force=.none) depots at the seat.
    const pool = try gs.addUnit("SHD-2H");
    try std.testing.expectEqual(seat, depotHqFor(&gs, gs.unit(pool).?));
    // A unit in a company also depots at the seat (default supplying_hq).
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    const lance = gs.force(co).?.children.items[0];
    try toe.moveUnitToForce(&gs, pool, lance);
    try std.testing.expectEqual(seat, depotHqFor(&gs, gs.unit(pool).?));
    // Set a different supplying_hq: the depot follows the company's home.
    const far = try founding.foundHq(&gs, "Far", .field, "alkaid");
    gs.force(co).?.supplying_hq = far;
    try std.testing.expectEqual(far, depotHqFor(&gs, gs.unit(pool).?));
    // Consumer: depotShortfall queries stock at the HQ depotHqFor returns.
    // Wreck the hull so it needs comp_ct; far has no stock → shortfall non-null.
    gs.unit(pool).?.markWreckedBy(.ammo); // needs comp_ct + comp_torso × 2
    try std.testing.expect(depotShortfall(&gs, gs.unit(pool).?) != null);
    // Stock far with all needed components → shortfall clears at the same HQ.
    try gs.addStock(.{ .hq = far }, "comp_ct", 1);
    try gs.addStock(.{ .hq = far }, "comp_torso", 2);
    try std.testing.expect(depotShortfall(&gs, gs.unit(pool).?) == null);
}

test "queueDepotRepair writes one .repair maintenance entry for a linked hull, none for unlinked (P3c.3)" {
    // Rule 67 / P3c.3: a newly-queued depot repair on a hull linked to a
    // HullInstance records exactly one .repair entry; a unit with hull_instance_id
    // == .none records none; a second call on an already-queued hull also records none.
    const hull_inst_mod = @import("../domain/hull_instance.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 33 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const hq_id = gs.seat();

    // Unit with a linked HullInstance.
    const uid = try gs.addUnit("SHD-2H");
    const u = gs.unit(uid).?;
    u.slots.items[1].condition = .destroyed; // ct.structure → comp_ct
    const hid: types.HullInstanceId = @enumFromInt(gs.next_hull_instance_id);
    gs.next_hull_instance_id += 1;
    try gs.hull_instances.put(gs.allocator(), hid, .{
        .id = hid,
        .base_key = u.chassis_key,
        .status = .active,
        .intro_year = 2750,
    });
    u.hull_instance_id = hid;

    // First queueDepotRepair: creates the job and writes one entry.
    try std.testing.expect(try queueDepotRepair(&gs, uid));
    try std.testing.expectEqual(@as(usize, 1), gs.maintenance_entries.items.len);
    try std.testing.expectEqual(hull_inst_mod.MaintenanceAction.repair, gs.maintenance_entries.items[0].action);
    try std.testing.expectEqual(hid, gs.maintenance_entries.items[0].hull_instance_id);
    try std.testing.expectEqual(gs.clock.day_index, gs.maintenance_entries.items[0].day);
    try std.testing.expectEqual(gs.bay_jobs.items[gs.bay_jobs.items.len - 1].cost, gs.maintenance_entries.items[0].cost);

    // Second call on the same unit (already queued): early return, no new entry.
    _ = try queueDepotRepair(&gs, uid);
    try std.testing.expectEqual(@as(usize, 1), gs.maintenance_entries.items.len);

    // Unit with hull_instance_id == .none: no entry written.
    const uid2 = try gs.addUnit("SHD-2H");
    gs.unit(uid2).?.slots.items[1].condition = .destroyed;
    _ = gs.takeStock(.{ .hq = hq_id }, "comp_ct", 1); // replenish for the second unit
    try gs.addStock(.{ .hq = hq_id }, "comp_ct", 1);
    try std.testing.expect(try queueDepotRepair(&gs, uid2));
    try std.testing.expectEqual(@as(usize, 1), gs.maintenance_entries.items.len); // still 1
}

test "bayCanRebuild delegates to canFabricate with the hull's ct.structure component" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7101 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .chief_engineer);
    const seat = gs.seat();
    // Medium (SHD-2H): comp_ct, fab_min_bay=1; seat bay level 1 suffices.
    try std.testing.expect(bayCanRebuild(&gs, seat, "SHD-2H"));
    // Assault (AS7-D): comp_ct_a, fab_min_bay=3; seat bay level 1 is too low.
    try std.testing.expect(!bayCanRebuild(&gs, seat, "AS7-D"));
    // Raising the bay level to 3 on a regional HQ allows assault rebuild.
    for (gs.hqs.getPtr(seat).?.facilities.items) |*f| {
        if (f.kind == .mek_bay) f.level = 3;
    }
    try std.testing.expect(bayCanRebuild(&gs, seat, "AS7-D"));
    // Lowering back to 2 still blocks assault (needs 3).
    for (gs.hqs.getPtr(seat).?.facilities.items) |*f| {
        if (f.kind == .mek_bay) f.level = 2;
    }
    try std.testing.expect(!bayCanRebuild(&gs, seat, "AS7-D"));
    // Consumer: bayCanRebuild delegates to canFabricate(gs, hq, componentFor("ct.structure", chassis)).
    // Assert equality directly: owner and consumer must agree on both chassis.
    try std.testing.expectEqual(
        bayCanRebuild(&gs, seat, "SHD-2H"),
        canFabricate(&gs, seat, part_mod.componentFor("ct.structure", "SHD-2H")),
    );
    try std.testing.expectEqual(
        bayCanRebuild(&gs, seat, "AS7-D"),
        canFabricate(&gs, seat, part_mod.componentFor("ct.structure", "AS7-D")),
    );
}

test "HQ retirement is atomic at every failing arena allocation and retry credits once" {
    const digest = @import("digest.zig");
    var failures: usize = 0;
    for (0..16) |fail_index| {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{});
        defer gs.deinit();
        _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
        const name = try gs.allocator().alloc(u8, 32_768);
        @memset(name, 'H');
        const other = try founding.foundHq(&gs, name, .regional, "skye");
        try artillery.syncMarkets(&gs);
        // Force actual ledger/log capacity preparation as well as archive storage.
        gs.ledger.transactions.capacity = gs.ledger.transactions.items.len;
        gs.event_log.capacity = gs.event_log.items.len;
        const before = digest.stateHash(&gs);
        const funds = gs.funds;
        const proceeds = market_mod.hqSaleProceeds(gs.hqs.getPtr(other).?);
        const txns = gs.ledger.transactions.items.len;
        const logs = gs.event_log.items.len;
        const arena_state = gs.arena.state;
        const child = gs.arena.child_allocator;
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = fail_index });
        gs.arena.state = .{};
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, .{ .sell_hq = other });
        gs.arena.state = arena_state;
        gs.arena.child_allocator = child;
        if (result) |_| {
            try std.testing.expect(!failing.has_induced_failure);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            failures += 1;
            _ = try commands.execute(&gs, .{ .sell_hq = other });
        }
        try std.testing.expectEqual(funds + proceeds, gs.funds);
        try std.testing.expectEqual(txns + 1, gs.ledger.transactions.items.len);
        try std.testing.expectEqual(logs + 1, gs.event_log.items.len);
        try std.testing.expectEqual(@as(usize, 1), gs.retired_hqs.count());
        try std.testing.expectEqual(@as(u32, 0), gs.retired_hqs.get(other).?.sold_day);
        const sold = digest.stateHash(&gs);
        try std.testing.expectError(error.UnknownHq, commands.execute(&gs, .{ .sell_hq = other }));
        try std.testing.expectEqual(sold, digest.stateHash(&gs));
        if (!failing.has_induced_failure) break;
    }
    try std.testing.expect(failures >= 2);
}

test "retirement retains contract log and terminal order provenance and removes live children" {
    const contract_mod = @import("../domain/contract.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const home = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    const other = try founding.foundHq(&gs, "Other", .regional, "skye");
    try artillery.syncMarkets(&gs);
    try @import("contract_market.zig").refresh(&gs);
    try @import("contract_market.zig").refreshListings(&gs);
    try @import("contract_market.zig").refreshCandidates(&gs);
    const company = try gs.createForce("Unassigned", .company, .none);
    gs.force(company).?.supplying_hq = other;
    const before = @import("digest.zig").stateHash(&gs);
    try std.testing.expectError(error.HqInUse, commands.execute(&gs, .{ .sell_hq = other }));
    try std.testing.expectEqual(before, @import("digest.zig").stateHash(&gs));
    gs.force(company).?.supplying_hq = home;
    const retained: contract_mod.Contract = .{ .id = @enumFromInt(gs.next_contract_id), .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "skye", .status = .completed, .offer_hq = other, .terms = .{ .length_months = 1, .base_pay_month = 0 } };
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), retained.id, retained);
    for ([_]part_mod.OrderStatus{ .sourcing, .in_transit, .delivered, .failed, .cancelled }) |status| {
        try gs.part_orders.append(gs.allocator(), .{ .part_key = "armor", .quantity = 1, .dest = .{ .hq = other }, .ordered_day = 0, .cost = 0, .status = status });
    }
    const transport = try gs.addUnit("UNION");
    gs.unit(transport).?.berth_hq = other;
    gs.people.values()[0].posted_hq = other;
    try gs.hq_links.append(gs.allocator(), .{ .a = home, .b = other, .level = 1, .established_day = 0 });
    _ = try commands.execute(&gs, .{ .sell_hq = other });
    try validateHqHistory(&gs);
    try std.testing.expectEqual(other, gs.contracts.get(retained.id).?.offer_hq);
    try std.testing.expectEqual(other, gs.event_log.items[gs.event_log.items.len - 1].hq);
    try std.testing.expectEqual(home, gs.unit(transport).?.berth_hq);
    try std.testing.expectEqual(types.HqId.none, gs.people.values()[0].posted_hq);
    for (gs.part_orders.items) |o| {
        try std.testing.expect(!o.inFlight());
        try std.testing.expectEqual(other, o.dest.hq);
    }
    for (gs.contract_offers.items) |c| try std.testing.expect(c.offer_hq != other);
    for (gs.market_listings.items) |l| try std.testing.expect(l.hq != other);
    for (gs.candidates.items) |c| try std.testing.expect(c.hq != other);
    try std.testing.expectEqual(@as(usize, 0), gs.hq_links.items.len);
    try std.testing.expectError(error.CorruptSave, validateHqReference(&gs, other, false));
    try validateHqReference(&gs, other, true);
    try std.testing.expectError(error.CorruptSave, validateHqReference(&gs, @enumFromInt(999), true));
    // Historical board provenance does not resurrect comms or supply services.
    try std.testing.expectEqual(home, @import("offer_rating.zig").intelHq(&gs, &retained));
    try std.testing.expectEqual(home, @import("contract_market.zig").offerBoardHq(&gs, &retained));
    const local_price = @import("field_supply.zig").localPriceMultBp(&gs, &retained);
    const liquidation = try treasury.liquidationValue(std.testing.allocator, &gs, .player);
    const archived = gs.retired_hqs.getPtr(other).?;
    archived.tier = .brigade;
    archived.planet_key = "galatea";
    try std.testing.expectEqual(local_price, @import("field_supply.zig").localPriceMultBp(&gs, &retained));
    try std.testing.expectEqual(liquidation, try treasury.liquidationValue(std.testing.allocator, &gs, .player));
    try std.testing.expect(gs.stockMap(.{ .hq = other }) == null);
    try std.testing.expectEqual(@as(u32, 0), baySlots(&gs, other));
    try std.testing.expectEqual(@as(types.CBills, 0), gs.treasuryBalance(.{ .hq = other }));
}

test "operational HQ reference categories never resolve through a retired identity" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const home = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    const other = try founding.foundHq(&gs, "Other", .regional, "skye");
    _ = try commands.execute(&gs, .{ .sell_hq = other });
    try validateHqHistory(&gs);
    // Each category is exercised independently, then removed again.
    try gs.contract_offers.append(gs.allocator(), .{ .id = .none, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "skye", .offer_hq = other, .terms = .{ .length_months = 1, .base_pay_month = 0 } });
    try std.testing.expectError(error.CorruptSave, validateHqHistory(&gs));
    gs.contract_offers.clearRetainingCapacity();
    try gs.part_orders.append(gs.allocator(), .{ .part_key = "armor", .quantity = 1, .dest = .{ .hq = other }, .ordered_day = 0, .cost = 0 });
    try std.testing.expectError(error.CorruptSave, validateHqHistory(&gs));
    gs.part_orders.items[0].status = .delivered;
    try validateHqHistory(&gs);
    gs.part_orders.clearRetainingCapacity();
    const uid = try gs.addUnit("UNION");
    gs.unit(uid).?.berth_hq = other;
    try std.testing.expectError(error.CorruptSave, validateHqHistory(&gs));
    gs.unit(uid).?.berth_hq = home;
    try gs.bay_jobs.append(gs.allocator(), .{ .hq = other, .kind = .refit, .unit = uid, .duration_days = 1, .queued_day = 0 });
    try std.testing.expectError(error.CorruptSave, validateHqHistory(&gs));
    gs.bay_jobs.clearRetainingCapacity();
    try gs.hq_links.append(gs.allocator(), .{ .a = home, .b = other, .level = 1, .established_day = 0 });
    try std.testing.expectError(error.CorruptSave, validateHqHistory(&gs));
    gs.hq_links.clearRetainingCapacity();
    try gs.stock_policies.append(gs.allocator(), .{ .hq = other, .part_key = "armor", .min = 1, .target = 2 });
    try std.testing.expectError(error.CorruptSave, validateHqHistory(&gs));
    gs.stock_policies.clearRetainingCapacity();
    try gs.policies.append(gs.allocator(), .{ .entity = .{ .hq = other }, .floor = 0, .monthly_cap = 0 });
    try std.testing.expectError(error.CorruptSave, validateHqHistory(&gs));
    gs.policies.clearRetainingCapacity();
    try gs.fund_couriers.append(gs.allocator(), .{ .to = .{ .hq = other }, .amount = 1, .sent_day = 0, .eta_day = 1 });
    try std.testing.expectError(error.CorruptSave, validateHqHistory(&gs));
    gs.fund_couriers.clearRetainingCapacity();
    try @import("contract_market.zig").refreshListings(&gs);
    try @import("contract_market.zig").refreshCandidates(&gs);
    try std.testing.expect(gs.market_listings.items.len > 0);
    try std.testing.expect(gs.candidates.items.len > 0);
    gs.market_listings.items[0].hq = other;
    try std.testing.expectError(error.CorruptSave, validateHqHistory(&gs));
    gs.market_listings.items[0].hq = home;
    gs.candidates.items[0].hq = other;
    try std.testing.expectError(error.CorruptSave, validateHqHistory(&gs));
    gs.candidates.items[0].hq = home;
    try validateHqHistory(&gs);
}

pub const BayTarget = union(enum) {
    unit: types.UnitId,
    artillery: types.ArtilleryFormationId,
    item: []const u8,
};

/// Typed target for the valid shared job kind. Malformed or absent targets
/// propagate corruption instead of manufacturing an ordinary hull identity.
pub fn bayTarget(gs: *GameState, job: *const state_mod.BayJob) error{CorruptSave}!BayTarget {
    return switch (job.kind) {
        .depot_repair, .reactivation, .refit => if (job.artillery == .none and job.item_key.len == 0 and gs.unit(job.unit) != null) .{ .unit = job.unit } else error.CorruptSave,
        .artillery_depot_repair => if (job.unit == .none and job.item_key.len == 0 and gs.artillery_formations.contains(job.artillery)) .{ .artillery = job.artillery } else error.CorruptSave,
        .fabrication => if (job.unit == .none and job.artillery == .none and part_mod.find(job.item_key) != null) .{ .item = job.item_key } else error.CorruptSave,
    };
}

test "ordinary depot accident replaces a shared artillery mechanic before the nonfailing commit completes" {
    const operations = @import("artillery_operations.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const formation = try operations.fixtureForTest(&gs, false);
    const injured = gs.artillery_formations.get(formation).?.tech;
    const replacement = try gs.hirePerson("Replacement", "Mechanic", .tech_mechanic);
    gs.person(replacement).?.weekly_hours = 100;
    const uid = try gs.addUnit("SCP-1N");
    const u = gs.unit(uid).?;
    u.tech = injured;
    u.quality = .f;
    u.status = .repairing;
    for (u.slots.items) |*slot| if (slot.class == .structure) {
        slot.condition = .destroyed;
    };
    var seed: u64 = 0;
    while (true) : (seed += 1) {
        var rng = rng_mod.Rng.init(seed);
        if (rollRepairFor(&rng, .maintenance, gs.person(injured).?.skill(.tech_mechanic).?, u.quality) == .clean and rng.roll2d6(.medical) == 2) break;
    }
    gs.rng = rng_mod.Rng.init(seed);
    try gs.bay_jobs.append(gs.allocator(), .{ .hq = gs.seat(), .kind = .depot_repair, .unit = uid, .duration_days = 1, .queued_day = 0, .started_day = 0, .done_day = 1 });
    gs.clock.day_index = 1;
    try runDaily(&gs);
    try std.testing.expectEqual(person_mod.Status.wounded, gs.person(injured).?.status);
    try std.testing.expectEqual(replacement, gs.unit(uid).?.tech);
    try std.testing.expectEqual(replacement, gs.artillery_formations.get(formation).?.tech);
    try std.testing.expectEqual(@as(usize, 0), gs.bay_jobs.items.len);
}

test "artillery waits for its local mechanic while sharing the ordinary HQ queue and bay capacity" {
    const operations = @import("artillery_operations.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const formation = try operations.fixtureForTest(&gs, false);
    const hq = gs.seat();
    for (gs.hqs.getPtr(hq).?.facilities.items) |*facility| if (facility.kind == .mek_bay) {
        facility.level = 1;
    };
    const f = gs.artillery_formations.get(formation).?;
    gs.person(f.tech).?.leave_until_day = 100;
    try gs.bay_jobs.appendSlice(gs.allocator(), &.{
        .{ .hq = hq, .kind = .artillery_depot_repair, .artillery = formation, .duration_days = 2, .queued_day = 0 },
        .{ .hq = hq, .kind = .fabrication, .item_key = "comp_chassis_h", .duration_days = 1, .queued_day = 0 },
    });
    try runDaily(&gs);
    try std.testing.expect(gs.bay_jobs.items[0].started_day == null);
    try std.testing.expectEqual(@as(?u32, 0), gs.bay_jobs.items[1].started_day);
    try std.testing.expectEqual(BayLoad{ .busy = 1, .queued = 1 }, bayLoad(&gs, hq));
    gs.person(f.tech).?.leave_until_day = null;
    gs.clock.day_index = 1;
    try runDaily(&gs);
    try std.testing.expectEqual(@as(usize, 1), gs.bay_jobs.items.len);
    try std.testing.expectEqual(@as(?u32, 1), gs.bay_jobs.items[0].started_day);
    try std.testing.expectEqual(@as(?u32, 3), gs.bay_jobs.items[0].done_day);
    gs.person(f.tech).?.leave_until_day = 100;
    gs.clock.day_index = 3;
    const digest = @import("digest.zig");
    const before = digest.stateHash(&gs);
    try runDaily(&gs);
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(BayLoad{ .busy = 1, .queued = 0 }, bayLoad(&gs, hq));
}
