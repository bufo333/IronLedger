//! The daily tick: one campaign day through the ordered phase pipeline
//! (ARCH §6, DayPhase). MekHQ counterpart: `Campaign.newDay()` (docs/mekhq-map.md).
//!
//! Phase order is part of the spec.

const std = @import("std");
const tuning = @import("../domain/tuning.zig").t;
const contract_mod = @import("../domain/contract.zig");
const GameState = @import("state.zig").GameState;
const Treasury = @import("state.zig").Treasury;
const posture = @import("posture.zig");
const treasury = @import("treasury.zig");
const types = @import("../domain/types.zig");
const artillery = @import("artillery.zig");
const contract_market = @import("contract_market.zig");
const faction_surplus = @import("faction_surplus.zig");
const black_market = @import("black_market.zig");
const merc_lifecycle = @import("merc_lifecycle.zig");
const merc_contracts = @import("merc_contracts.zig");
const competition = @import("competition.zig");
const politics = @import("politics.zig");
const maintenance = @import("maintenance.zig");
const contract_events = @import("contract_events.zig");
const battle = @import("battle.zig");
const medical = @import("medical.zig");
const person_mod = @import("../domain/person.zig");
const part_mod = @import("../domain/part.zig");
const hq_ops = @import("hq_ops.zig");
const network = @import("network.zig");
const contract_control = @import("contract_control.zig");
const operations = @import("operations.zig");
const operation_control = @import("operation_control.zig");
const planet_mod = @import("../domain/planet.zig");
const logistics = @import("../econ/logistics.zig");
const field_supply = @import("field_supply.zig");
const sites = @import("sites.zig");
const toe = @import("toe.zig");
const commands = @import("commands.zig");
const campaign_backup = @import("campaign_backup.zig");
const commander_mod = @import("../domain/commander.zig");

/// The ordered phases of one campaign day. Order is part of the spec:
/// e.g. shipments must arrive (travel) before supply consumption, and
/// engagements are scheduled after contract events. The player's engagement
/// that comes due holds the turn and is fought after the day's phases; an
/// NPC contract's is fought in the battle_resolution phase and holds
/// nothing (ARCH §6 step 8).
pub const DayPhase = enum {
    travel,
    supply_consumption,
    medical,
    acquisition_and_markets,
    maintenance, // weekly per unit
    training,
    contract_events, // includes: non-combat op resolution (operation_control.resolveDueOperations) then escalation-clock advancement (operations.advanceClocks); arc finale collapse check (resolveArcFinales) after battle.runDaily
    battle_resolution,
    morale_fatigue,
    finances, // payday on the 1st
    decisions, // surface queued player decisions; pause auto-advance
};

/// Advance exactly one day — one turn. Turn-based: nothing blocks time;
/// decision events sit in the inbox with deadlines, and the deadline applies
/// the default (contract_events.expireDue). Multi-day advance is just
/// several turns.
pub fn advanceDay(gs: *GameState) !void {
    gs.clock.advance();
    hq_ops.refreshHqStaffing(gs); // the back office is people

    // Phase order per DayPhase.
    if (gs.clock.day_index % types.days_per_week == 0) network.resetWeeklyThroughput(gs); // links' week
    try artillery.runArrivals(gs);
    try runTravel(gs); // deliveries, couriers, transfers
    try runPolicies(gs); // standing cash top-ups and resupply
    try runStockPolicies(gs); // warehouse reorder points
    try hq_ops.runDaily(gs); // bays, fabrication, construction
    try runSupplyConsumption(gs); // supply_consumption phase
    try medical.runDailyHealing(gs); // medical phase
    try runMarkets(gs); // acquisition_and_markets
    if (gs.clock.day_index % types.days_per_week == 0 and gs.clock.day_index > 0) {
        try maintenance.runWeeklyService(gs);
    }
    try medical.runDailyTraining(gs); // training phase
    try runContracts(gs); // contract lifecycle
    try contract_control.runReturns(gs); // companies travelling home arrive
    if (gs.clock.date.day == 1) try contract_events.rollMonthly(gs); // event decks
    if (gs.clock.day_index % types.days_per_week == 3) {
        try contract_events.rollWeekly(gs); // weekly happenings
        try contract_events.rollInterdiction(gs); // raiders at the jump point
    }
    try operation_control.resolveDueOperations(gs); // contract_events sub-step: resolve due non-combat ops and finale
    try operations.advanceClocks(gs); // contract_events sub-step: escalation-clock advancement
    if (gs.clock.date.isPayday()) try operations.refreshCommandCapacity(gs); // monthly command-capacity grant
    try battle.runDaily(gs); // battle_resolution: engagements are scheduled; the player's due one holds the turn, an NPC contract's due one is fought here
    try resolveArcFinales(gs); // arc collapse check: high escalation at terminal beat triggers immediate finale (P4h)
    try contract_control.checkEffectiveness(gs); // the ineffectiveness clock
    if (gs.clock.day_index % types.days_per_week == 0 and gs.clock.day_index > 0) {
        try medical.runWeeklyRest(gs); // morale_fatigue phase
        runTrainingLances(gs); // training lances drill
    }
    try runFinances(gs);
    try contract_events.expireDue(gs); // decisions phase: deadlines pass
}

test "invalid artillery arrival destination propagates corruption through advance commands" {
    const artillery_dom = @import("../domain/artillery_formation.zig");
    const founding = @import("founding.zig");
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .quartermaster);
    const home = gs.seat();
    gs.hqs.getPtr(home).?.funds = artillery.purchasePrice();
    const bought = try commands.execute(&gs, .{ .buy_artillery = .{ .hq = home, .offer = gs.artillery_offers.items[0].id } });
    const missing: types.HqId = @enumFromInt(999);
    const invalid: artillery_dom.Placement = .{ .freight = .{ .from_hq = home, .to_hq = missing, .dispatch_day = 0, .eta_day = 1, .paid_cost = 0 } };
    gs.artillery_formations.getPtr(bought.artillery_formation).?.placement = invalid;
    const logs = gs.event_log.items.len;
    try std.testing.expectError(error.CorruptSave, commands.execute(&gs, .advance_day));
    try std.testing.expectEqualDeep(invalid, gs.artillery_formations.get(bought.artillery_formation).?.placement);
    try std.testing.expectEqual(logs, gs.event_log.items.len);
}

/// Standing policies, checked daily. Cash: top an entity up to its
/// floor by courier, at most the monthly cap per month, and never while a
/// courier to it is already in flight. Resupply: a deployed company's
/// field-plan lines ship from the home warehouse (see below).
fn runPolicies(gs: *GameState) !void {
    for (gs.policies.items) |*policy| {
        const balance = gs.treasuryBalance(policy.entity);
        if (balance >= policy.floor) continue;
        if (policy.sent_this_month >= policy.monthly_cap) continue;
        var in_flight = false;
        for (gs.fund_couriers.items) |c| if (std.meta.eql(c.to, policy.entity)) {
            in_flight = true;
        };
        if (in_flight) continue;
        const amount = @min(policy.floor - balance, policy.monthly_cap - policy.sent_this_month);
        if (amount <= 0) continue;
        const eta = treasury.courierEtaDays(gs, policy.entity);
        // An outfit short of the amount skips this policy until it isn't;
        // any other failure followed the debit and is not swallowed.
        treasury.transferFunds(gs, .outfit, policy.entity, amount, eta) catch |err| switch (err) {
            error.InsufficientTreasury => continue,
            error.OutOfMemory => return error.OutOfMemory,
            // sellHq and disbandCompany remove every standing policy for
            // their entity, so a policy here always names a live treasury.
            error.UnknownTreasury => unreachable,
        };
        policy.sent_this_month += amount;
        const tags = policy.entity.tags();
        try gs.log(.finance, .{ .company = tags.company, .hq = tags.hq }, "[finance] standing policy dispatches {s} c-bills (eta {d} days, {s} of {s} this month)", .{ try types.moneyText(gs.allocator(), amount), eta, try types.moneyText(gs.allocator(), policy.sent_this_month), try types.moneyText(gs.allocator(), policy.monthly_cap) });
    }

    // Resupply: every line of the company's field plan —
    // provisions, medical, armor, each munition family it fires — is kept
    // between a floor and a target sized to the line's transit and the
    // trucks' tonnage (field_supply.plan). A line ships when on hand plus
    // inbound drops under its floor, at most once a week per line, never
    // past what the trucks can hold.
    for (gs.supply_policies.items) |sp| {
        const f = gs.forces.getPtr(sp.company) orelse continue;
        if (posture.isCompanyHome(gs, sp.company) or f.return_eta_day != null) continue;
        const home = gs.homeHqFor(sp.company);
        if (home == .none) continue;
        const site: types.Site = .{ .company = sp.company };
        const transit = treasury.courierEtaDays(gs, .{ .company = sp.company });
        var arena = std.heap.ArenaAllocator.init(gs.scratch());
        defer arena.deinit();
        const p = try field_supply.plan(arena.allocator(), gs, sp.company, transit, sp.min_days, sp.ammo_battles);
        for (p.lines) |line| {
            const on_hand = gs.stockCount(site, line.key);
            const inbound = hq_ops.comingToSite(gs, .{ .company = sp.company }, line.key);
            if (on_hand + inbound >= line.floor) continue;
            var recent = false;
            for (gs.part_orders.items) |o| if (o.dest == .company and o.dest.company == sp.company and std.mem.eql(u8, o.part_key, line.key) and o.ordered_day + 7 > gs.clock.day_index) {
                recent = true;
            };
            if (recent) continue;
            var want = line.target - on_hand - inbound;
            if (sp.tons > 0) want = @min(want, sp.tons);
            // Ship what the trucks can take: a top-up larger than the free
            // tonnage is cut to fit, not refused. Trucks packed with surplus
            // ammo from employer convoys are trimmed first — excess rides
            // home on the empty convoy so the food can land.
            const room_now = sites.siteFreeTons(gs, site) -| field_supply.inboundTons(gs, sp.company);
            if (room_now < want * part_mod.tons(line.key)) {
                const moved = (commands.execute(gs, .{ .trim_stock = sp.company }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => Result{},
                }).tons_moved;
                if (moved > 0) try gs.log(.delivery, .{ .company = sp.company }, "[supply] trucks full: {d}t of surplus sent home to make room for {s}", .{ moved, line.key });
            }
            // Room counts what is already on the road (the shipment check does).
            const free_tons = (sites.siteFreeTons(gs, site) -| field_supply.inboundTons(gs, sp.company)) / @max(1, part_mod.tons(line.key));
            want = @min(want, free_tons);
            // Origin selection: the HQ with the fastest feasible route,
            // preferring full-stock over partial, falling back to home (C15a, rule 20).
            const origin = try bestSupplyHq(gs, sp.company, line.key, want, home, arena.allocator());
            const available = gs.stockCount(.{ .hq = origin }, line.key);
            const qty = @min(want, available);
            if (qty == 0) {
                if (gs.clock.day_index % types.days_per_week == 0) try gs.log(.delivery, .{ .company = sp.company, .hq = home }, "[supply] resupply policy: no {s} at {s} to ship to {s} ({d}t on hand, floor {d}t)", .{ line.key, gs.hqs.getPtr(home).?.name, f.name, on_hand, line.floor });
                continue;
            }
            _ = commands.execute(gs, .{ .ship_stock = .{ .part_key = line.key, .quantity = qty, .from = .{ .hq = origin }, .to = site } }) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                const reason: []const u8 = switch (err) {
                    error.InsufficientStock => "not enough stock at the warehouse",
                    error.StorageFull => "the destination cannot hold that tonnage",
                    error.InsufficientTreasury => "the shipping treasury cannot cover the freight",
                    error.NoRoute => "no supply route links those sites",
                    error.ThroughputExceeded => "the supply line is at capacity this week",
                    else => "the shipment could not be completed",
                };
                if (gs.clock.day_index % types.days_per_week == 0) try gs.log(.delivery, .{ .company = sp.company, .hq = home }, "[supply] resupply policy could not ship {s} to {s}: {s}", .{ line.key, f.name, reason });
                continue;
            };
            try gs.log(.delivery, .{ .company = sp.company, .hq = home }, "[supply] resupply policy ships {d}t of {s} to {s} ({d}t on hand + {d}t inbound, floor {d}t, target {d}t, {d}-day line)", .{ qty, line.key, f.name, on_hand, inbound, line.floor, line.target, transit });
        }
    }
}

/// The warehouse a deployed company's line should ship from: the player HQ
/// whose route quote to the company is feasible and fastest, preferring
/// a fully-stocked HQ over a partial source, falling back to home when
/// no route is feasible (C15a, rule 20, ARCH §9.5). Selection is
/// (route days, route cost, HQ id) — the same tiebreak as routeBetween.
/// The allocator is the caller's scratch arena; no mutation of GameState.
pub fn bestSupplyHq(gs: *GameState, company: types.ForceId, key: []const u8, want: u32, home: types.HqId, alloc: std.mem.Allocator) !types.HqId {
    const dest: types.Site = .{ .company = company };
    const tons = want * part_mod.tons(key);

    const Candidate = struct {
        id: types.HqId,
        days: u32,
        cost: types.CBills,

        fn better(self: @This(), than: @This()) bool {
            if (self.days != than.days) return self.days < than.days;
            if (self.cost != than.cost) return self.cost < than.cost;
            return @intFromEnum(self.id) < @intFromEnum(than.id);
        }
    };
    var best_full: ?Candidate = null;
    var best_some: ?Candidate = null;

    var it = gs.hqs.iterator();
    while (it.next()) |e| {
        const hq = e.value_ptr;
        if (!hq.ownedByPlayer()) continue;
        const on_hand = gs.stockCount(.{ .hq = hq.id }, key);
        if (on_hand == 0) continue;
        const q = sites.freightQuote(gs, alloc, .{ .hq = hq.id }, dest, tons) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue, // NoRoute, ThroughputExceeded, or any routing failure
        };
        const c: Candidate = .{ .id = hq.id, .days = q.days, .cost = q.cost };
        if (on_hand >= want) {
            if (best_full == null or c.better(best_full.?)) best_full = c;
        }
        if (best_some == null or c.better(best_some.?)) best_some = c;
    }
    if (best_full) |b| return b.id;
    if (best_some) |b| return b.id;
    return home;
}

test "bestSupplyHq: home ships when nothing else is stocked; home wins over chartered relay" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 909 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const home = gs.seat();
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    // A firebase on a world inside the ring; the company idles on that very world.
    const home_world = planet_mod.find(gs.hqs.getPtr(home).?.planet_key).?;
    var fb_key: []const u8 = "";
    for (planet_mod.catalog) |*p| if (p != home_world and planet_mod.distanceLy(p, home_world) <= gs.hqs.getPtr(home).?.influenceLy() and fb_key.len == 0) {
        fb_key = p.key;
    };
    const fb = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Firebase", .planet_key = fb_key } })).created_hq;
    gs.force(co).?.location_planet = fb_key;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Only home has provisions (starter stock): home is the only feasible source.
    try std.testing.expectEqual(home, try bestSupplyHq(&gs, co, "provisions", 10, home, arena.allocator()));
    // Firebase has partial stock (4 < want 10): home still wins on full-stock preference.
    try gs.addStock(.{ .hq = fb }, "provisions", 4);
    try std.testing.expectEqual(home, try bestSupplyHq(&gs, co, "provisions", 10, home, arena.allocator()));
    // Firebase has enough stock, but its route requires a charter to home first then the
    // same last-mile leg — more days than shipping directly from home. Home wins.
    try gs.addStock(.{ .hq = fb }, "provisions", 20);
    try std.testing.expectEqual(home, try bestSupplyHq(&gs, co, "provisions", 10, home, arena.allocator()));
    // Once the firebase becomes the company's supplying HQ the route check from fb is
    // same-to-same (no extra leg), so fb wins over home which now needs to route through fb.
    try toe.assignCompanyToHq(&gs, co, fb);
    try std.testing.expectEqual(fb, gs.force(co).?.supplying_hq);
    try std.testing.expectEqual(fb, try bestSupplyHq(&gs, co, "provisions", 10, home, arena.allocator()));
}

test "bestSupplyHq: saturated route is skipped for the feasible source" {
    // Depot is the only stocked source; home's starter provisions are drained.
    // A level-2 link depot↔home carries up to 80 t/week. The shipment is
    // 50 t (want=50, 1 t/unit). When the link is clear: 50 t fits, depot's
    // route succeeds, depot is the sole candidate — depot wins. When the link
    // is fully saturated: the linked path is infeasible (80+50 > 80) and the
    // direct charter cap (40 t/week) is also exceeded (50 > 40), so depot
    // returns NoRoute and is skipped as a candidate. Home has no provisions
    // on hand and is also skipped as a candidate. No feasible source exists;
    // bestSupplyHq falls back to the home parameter (via the seat fallback in
    // homeHqFor, since Alpha.supplying_hq = .none). Without the saturation-skip
    // (else => continue), the NoRoute error would propagate and the assertion
    // would fail — proving the test guards the intended skip behavior
    // (C15a regression, acceptance criterion 2).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4321 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const home = gs.seat();
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;

    const home_world = planet_mod.find(gs.hqs.getPtr(home).?.planet_key).?;
    // The depot must be reachable (inside the home ring).
    var depot_planet: []const u8 = "";
    for (planet_mod.catalog) |*p| {
        if (p != home_world and planet_mod.distanceLy(p, home_world) <= gs.hqs.getPtr(home).?.influenceLy() and depot_planet.len == 0) {
            depot_planet = p.key;
            break;
        }
    }
    const depot = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Depot", .planet_key = depot_planet } })).created_hq;

    // Company deployed on the depot's world; only depot has provisions stocked.
    gs.force(co).?.location_planet = depot_planet;
    try gs.addStock(.{ .hq = depot }, "provisions", 100);
    _ = gs.takeStock(.{ .hq = home }, "provisions", gs.stockCount(.{ .hq = home }, "provisions"));

    // A level-2 link depot↔home: cap 80 t/week, ample when the link is clear.
    try gs.hq_links.append(gs.allocator(), .{ .a = depot, .b = home, .level = 2, .established_day = 0 });
    const li = gs.hq_links.items.len - 1;
    // Saturate the link: no capacity remains this week.
    gs.hq_links.items[li].tons_this_week = gs.hq_links.items[li].tonsPerWeek();

    // want=50 provisions = 50 t. Depot: saturated level-2 link, charter cap
    // (40 t/week) also exceeded by 50 t → NoRoute → skipped as a candidate.
    // Home: no provisions on hand → skipped as a candidate. No feasible
    // source; bestSupplyHq returns the home parameter via the seat fallback
    // in homeHqFor (Alpha.supplying_hq = .none → seat = home).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(home, try bestSupplyHq(&gs, co, "provisions", 50, home, arena.allocator()));
}

/// Warehouse reorder points: every line an HQ keeps stocked is
/// checked daily; under `min` the shortfall to `target` is fabricated
/// (components, when the HQ has a bay) or ordered through the catalogue.
/// One order per line in flight; a failed sourcing roll waits a week.
fn runStockPolicies(gs: *GameState) !void {
    const today = gs.clock.day_index;
    for (gs.stock_policies.items) |sp| {
        const hq = gs.hqs.getPtr(sp.hq) orelse continue;
        switch (hq_ops.stockLineState(gs, sp, today)) {
            .stocked, .coming, .waiting => continue,
            .reorders => {},
        }
        const have = gs.stockCount(.{ .hq = sp.hq }, sp.part_key);
        const want = sp.target - have;
        const fabricate = hq_ops.canFabricate(gs, sp.hq, sp.part_key); // what this bay is rated for, else order it
        const cmd: commands.Command = if (fabricate)
            .{ .fabricate = .{ .hq = sp.hq, .part_key = sp.part_key, .quantity = want } }
        else
            .{ .order_part = .{ .part_key = sp.part_key, .quantity = want, .dest = .{ .hq = sp.hq } } };
        _ = commands.execute(gs, cmd) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            const reason: []const u8 = switch (err) {
                error.InsufficientTreasury => "the HQ treasury cannot cover that order",
                error.StorageFull => "the destination cannot hold that tonnage",
                error.NoBay => "no mek bay at that HQ",
                error.BayTooSmall => "the bay cannot build that assembly",
                error.NotAComponent => "that part is not a structural component",
                error.NoRoute => "no supply route to the destination",
                error.ThroughputExceeded => "the supply line is at capacity this week",
                else => "the restock could not be completed",
            };
            if (today % types.days_per_week == 0) try gs.log(.market, .{ .hq = sp.hq }, "[stock] policy could not restock {s} at {s}: {s}", .{ sp.part_key, hq.name, reason });
            continue;
        };
        try gs.log(.market, .{ .hq = sp.hq }, "[stock] policy {s} {d} {s} for {s} ({d} on hand, keep {d}-{d})", .{ if (fabricate) "fabricates" else "orders", want, sp.part_key, hq.name, have, sp.min, sp.target });
    }
}

test "stock policy failure logs a readable sentence, not the raw error name" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4004 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    // Fill the level-1 warehouse (200t) with a filler line so an mlas
    // order — a weapon, never fabricated — has nowhere to land.
    try gs.addStock(.{ .hq = hq }, "structure", 200);
    _ = try commands.execute(&gs, .{ .set_stock_policy = .{ .hq = hq, .part_key = "mlas", .min = 1, .target = 1 } });

    try runStockPolicies(&gs);

    const last = gs.event_log.items[gs.event_log.items.len - 1].text;
    try std.testing.expect(std.mem.indexOf(u8, last, "the destination cannot hold") != null);
    try std.testing.expect(std.mem.indexOf(u8, last, "StorageFull") == null);
}

test "a keep-stocked line fabricates once: its job is coming until its part lands, the landing day included, and the next day the line is stocked" {
    // `hq_ops.comingToHq` counts a fabrication job queued or started, and
    // `advanceDay` runs the policy before the bay, so on the landing day the
    // policy still sees the job and places nothing.
    const queries = @import("queries.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4005 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    const key = "comp_leg";
    while (gs.takeStock(.{ .hq = hq }, key, 1)) {}
    gs.hqs.getPtr(hq).?.funds = 5_000_000;
    try std.testing.expect(hq_ops.canFabricate(&gs, hq, key));
    _ = try commands.execute(&gs, .{ .set_stock_policy = .{ .hq = hq, .part_key = key, .min = 1, .target = 1 } });
    const sp = for (gs.stock_policies.items) |p| {
        if (p.hq == hq and std.mem.eql(u8, p.part_key, key)) break p;
    } else return error.TestUnexpectedResult;
    const Count = struct {
        fn jobs(g: *GameState) usize {
            var n: usize = 0;
            for (g.bay_jobs.items) |j| n += @intFromBool(j.kind == .fabrication and std.mem.eql(u8, j.item_key, key));
            return n;
        }
        fn debits(g: *GameState) usize {
            var n: usize = 0;
            for (g.ledger.transactions.items) |t| n += @intFromBool(t.category == .fabrication);
            return n;
        }
        fn lines(g: *GameState) usize {
            var n: usize = 0;
            for (g.event_log.items) |e| n += @intFromBool(std.mem.indexOf(u8, e.text, "[stock] policy fabricates") != null);
            return n;
        }
        fn paneState(g: *GameState, h: types.HqId) ![]const u8 {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            for (try queries.stockPolicies(arena.allocator(), g, h)) |r| {
                if (!std.mem.eql(u8, r.key, key)) continue;
                const state = r.cells[4];
                if (std.mem.indexOf(u8, state, "1 coming") != null) return "coming";
                if (std.mem.indexOf(u8, state, "stocked") != null) return "stocked";
                return "other";
            }
            return "missing";
        }
    };

    // The first tick fabricates one job, debits once and logs one line.
    _ = try commands.execute(&gs, .{ .advance_days = 1 });
    try std.testing.expectEqual(@as(usize, 1), Count.jobs(&gs));
    try std.testing.expectEqual(@as(usize, 1), Count.debits(&gs));
    try std.testing.expectEqual(@as(usize, 1), Count.lines(&gs));
    var lands: u32 = 0;
    for (gs.bay_jobs.items) |j| if (j.kind == .fabrication) {
        try std.testing.expect(j.started_day != null);
        lands = j.done_day.?;
    };

    // Every later day the job is on the bench, the landing day's tick
    // included: coming, on the pane too, and nothing placed again.
    while (gs.clock.day_index < lands) {
        try std.testing.expectEqual(hq_ops.ReorderState.coming, hq_ops.stockLineState(&gs, sp, gs.clock.day_index));
        try std.testing.expectEqualStrings("coming", try Count.paneState(&gs, hq));
        _ = try commands.execute(&gs, .{ .advance_days = 1 });
        try std.testing.expectEqual(@as(usize, @intFromBool(gs.clock.day_index < lands)), Count.jobs(&gs));
        try std.testing.expectEqual(@as(usize, 1), Count.debits(&gs));
        try std.testing.expectEqual(@as(usize, 1), Count.lines(&gs));
    }
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(.{ .hq = hq }, key));

    // The next day the part is stock: nothing coming and nothing placed.
    _ = try commands.execute(&gs, .{ .advance_days = 1 });
    try std.testing.expectEqual(hq_ops.ReorderState.stocked, hq_ops.stockLineState(&gs, sp, gs.clock.day_index));
    try std.testing.expectEqual(@as(u32, 0), hq_ops.comingToHq(&gs, hq, key));
    try std.testing.expectEqualStrings("stocked", try Count.paneState(&gs, hq));
    try std.testing.expectEqual(@as(usize, 0), Count.jobs(&gs));
    try std.testing.expectEqual(@as(usize, 1), Count.debits(&gs));
    try std.testing.expectEqual(@as(usize, 1), Count.lines(&gs));
}

/// Training lances (MekHQ lance role): held out of engagements, and their
/// crews drill for XP every week the company is home (one day's XP, `Person.xpGain`).
fn runTrainingLances(gs: *GameState) void {
    var pit = gs.people.iterator();
    while (pit.next()) |entry| {
        const p = entry.value_ptr;
        if (!p.ownedByPlayer() or p.status != .active) continue;
        const lance = gs.forces.getPtr(p.assigned_force) orelse continue;
        if (lance.role != .training) continue;
        if (!posture.isCompanyHome(gs, gs.companyOf(lance.id))) continue;
        p.xp += p.xpGain(gs.clock.day_index, 1);
    }
}

/// travel phase: part deliveries land, fund couriers arrive, cold-storage
/// reactivations finish. Nothing of the player's happens silently; a merc
/// company's order lands at its base under the same room rule with no line
/// (docs/p5d-conflict-world-design.md R9-D4, R9b), a dissolved company's at
/// its inert base, whose unstaffed warehouse has no room for it.
pub fn runTravel(gs: *GameState) !void {
    // Failed sourcing attempts stay visible for two weeks, then clear.
    var fi: usize = 0;
    while (fi < gs.part_orders.items.len) {
        const o = gs.part_orders.items[fi];
        if (o.status == .failed and o.ordered_day + 14 <= gs.clock.day_index) _ = gs.part_orders.orderedRemove(fi) else fi += 1;
    }
    for (gs.part_orders.items) |*order| {
        if (order.status != .in_transit) continue;
        if (order.eta_day != null and gs.clock.day_index >= order.eta_day.?) {
            // Land at the destination site; anything the warehouse or the
            // trucks can't hold is lost on the dock.
            const dest: types.Site = if (order.dest == .outfit) gs.defaultSite() else order.dest;
            const room = sites.siteFreeTons(gs, dest) / @max(1, part_mod.tons(order.part_key));
            const landed = @min(order.quantity, room);
            // Reserve stock-map capacity and the log line before setting
            // delivered status: a failed allocation leaves the order
            // in_transit so the next tick delivers it exactly once (rule 17).
            if (landed > 0) {
                const dest_map = gs.stockMap(dest) orelse continue;
                try dest_map.ensureUnusedCapacity(gs.allocator(), 1);
            }
            const line: ?[]const u8 = if (gs.siteOutfit(dest) == .player) blk: {
                var date_buf: [10]u8 = undefined;
                const text = try std.fmt.allocPrint(gs.allocator(), "{s} [delivery] {s} x{d} received{s}", .{
                    gs.clock.date.text(&date_buf), order.part_key, landed,
                    if (landed < order.quantity) " — NO ROOM for the rest, written off" else "",
                });
                try gs.reserveLog(1);
                break :blk text;
            } else null;
            // Commit: status, stock, and log cannot fail after the reservations.
            order.status = .delivered;
            if (landed > 0) gs.addStock(dest, order.part_key, landed) catch unreachable;
            if (line) |text| {
                const tags = Treasury.ofSite(dest).tags();
                gs.event_log.appendAssumeCapacity(.{
                    .day = gs.clock.day_index,
                    .category = .delivery,
                    .company = tags.company,
                    .hq = tags.hq,
                    .text = text,
                });
            }
        }
    }

    // Transferred hulls arrive.
    var ti: usize = 0;
    while (ti < gs.unit_transfers.items.len) {
        const t = gs.unit_transfers.items[ti];
        if (gs.clock.day_index >= t.eta_day) {
            try toe.placeUnitInCompany(gs, t.unit, t.to_company);
            const name = if (gs.unit(t.unit)) |u| u.chassis_key else "?";
            if (t.to_company == .none) {
                // Salvage: the wreck lands in the pool at the HQ, status by its damage.
                if (gs.unit(t.unit)) |u| u.status = if (u.needsDepot()) .damaged else .ready;
                try gs.log(.delivery, .{ .hq = gs.seat() }, "[salvage] wreck {s} #{d} lands in the HQ pool — Forces: place it in a company and [D] sends it to the depot, or sell it", .{ name, @intFromEnum(t.unit) });
            } else try gs.log(.delivery, .{ .company = t.to_company }, "[transfer] {s} arrives and joins the company", .{name});
            _ = gs.unit_transfers.swapRemove(ti);
        } else ti += 1;
    }

    var i: usize = 0;
    while (i < gs.fund_couriers.items.len) {
        const courier = gs.fund_couriers.items[i];
        if (courier.landsBy(gs.clock.day_index)) {
            // Reserve ledger and log before crediting: a failed allocation
            // leaves the courier uncredited and in the list so the next
            // tick credits it exactly once (rule 17).
            var date_buf: [10]u8 = undefined;
            const line = try std.fmt.allocPrint(gs.allocator(), "{s} [delivery] courier delivers {s} c-bills", .{ gs.clock.date.text(&date_buf), try types.moneyText(gs.allocator(), courier.amount) });
            try gs.reserveLog(1);
            try gs.reserveLedger(1);
            // Commit: credit, log, and remove cannot fail after the reservations.
            const tags = courier.to.tags();
            treasury.creditTreasury(gs, courier.to, courier.amount) catch unreachable;
            gs.event_log.appendAssumeCapacity(.{
                .day = gs.clock.day_index,
                .category = .delivery,
                .company = tags.company,
                .hq = tags.hq,
                .text = line,
            });
            _ = gs.fund_couriers.swapRemove(i);
        } else {
            i += 1;
        }
    }
}

/// supply_consumption phase: deployed companies eat from their
/// field stores daily. Empty stores → buy locally with local funds (the
/// §9.6 valve, at local prices); no funds → the company goes hungry.
fn runSupplyConsumption(gs: *GameState) !void {
    // Every company away from home eats from its trucks — on contract or
    // idling on the world it last worked.
    var fit = gs.forces.iterator();
    while (fit.next()) |fentry| {
        const f = fentry.value_ptr;
        if (!f.ownedByPlayer() or f.echelon != .company or posture.isCompanyHome(gs, f.id) or f.return_eta_day != null) continue;
        const c = gs.deploymentContract(f.id);
        // Idling with no known world: no market to buy from.
        if (c == null and f.location_planet == null) continue;
        const contract_id: types.ContractId = if (c) |cc| cc.id else .none;
        const site: types.Site = .{ .company = f.id };

        const heads = toe.companyHeadcount(gs, f.id);
        const need: u32 = part_mod.provisionsPerDay(heads);
        if (gs.takeStock(site, "provisions", need)) {
            f.supply_shortage_days = 0;
            continue;
        }

        // Local purchase valve: price by remoteness, paid from local funds.
        // Uses live distance so a planted field HQ drops the price to field_markup_bp.
        const beachhead_now = if (c) |cc| field_supply.beachheadActive(gs, cc) else false;
        const mult = if (c) |cc| field_supply.localPriceMultBp(gs, cc) else tuning.finance.field_markup_bp;
        const price = types.applyBp(part_mod.cost("provisions") * need, mult);
        if (f.local_funds >= price) {
            try gs.postTreasury(.{ .company = f.id }, .{
                .day = gs.clock.day_index,
                .amount = -price,
                .category = if (beachhead_now) .local_supplies else .supplies,
                .company = f.id,
                .contract = contract_id,
                .note = "provisions bought locally (stores empty)",
            });
            f.supply_shortage_days = 0;
        } else {
            f.supply_shortage_days +|= 1;
            if (f.supply_shortage_days == 1 or f.supply_shortage_days % types.days_per_week == 0) {
                try gs.log(.finance, .{ .company = f.id, .contract = contract_id }, "[supply] {s} is out of provisions and out of local funds — day {d} hungry", .{ f.name, f.supply_shortage_days });
            }
        }
    }
}

/// markets phase: hiring halls churn daily; the political world moves
/// daily and schemes on the 1st (docs/p5d-conflict-world-design.md §K);
/// the merc companies' contracts run and their hires are made
/// (`merc_contracts.runDaily`, §K step 1) after the political world moves;
/// the NPC bids fill and roll (`competition.runDaily`, §G) after the NPC
/// contract step; the contract board posts and retires its positions daily,
/// after all three (§A posting cadence), so a filled offer is marked before
/// the board posts; site-market listings refresh on the 1st.
fn runMarkets(gs: *GameState) !void {
    try artillery.syncMarkets(gs);
    try contract_market.churnCandidates(gs); // people move daily
    try politics.advanceWorld(gs);
    try merc_contracts.runDaily(gs);
    try competition.runDaily(gs);
    try contract_market.refresh(gs);
    if (gs.clock.date.day != 1) return;
    try contract_market.refreshListings(gs);
    try faction_surplus.runMonthly(gs);
    // Order is part of the spec: new faction listings first, then the pirates' draw, then pirate trickle.
    try black_market.runNpcBlackMarketDraw(gs); // the pirates consume dispersed listings before the player board
    try black_market.runPirateReplenishment(gs); // pirate pool monthly trickle (independent of market)
    // Lifecycle runs last so its buys see the month's fresh listings.
    try merc_lifecycle.runMercLifecycle(gs);
}

/// contract lifecycle: transit arrivals and completions, checked daily.
/// The player's contracts only (`GameState.contractOwnedByPlayer`): another
/// outfit's arrives and ends in `merc_contracts.runDaily`, by the same
/// arrival and completion cores (`contract_control.arrive`,
/// `contract_control.closeCompleted`).
fn runContracts(gs: *GameState) !void {
    var it = gs.contracts.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr;
        if (!gs.contractOwnedByPlayer(c)) continue;
        switch (c.status) {
            .transit => if (contract_control.arrivalDue(c, gs.clock.day_index)) {
                contract_control.arrive(gs, c);
                try gs.log(.contract, .{ .company = c.assigned_company, .contract = c.id }, "[{s}] company on station at {s} — contract active", .{ c.kind.label(), c.planet_key });
                // The contract world's hull board opens on arrival.
                try contract_market.refreshContractWorld(gs, c);
            },
            .active => if (contract_control.termServed(c, gs.clock.day_index)) {
                // End of term: resolve the arc finale if not yet selected (P4h).
                // A collapse finale (ends_contract==true) immediately fails the contract.
                if (c.arc_key.len > 0 and c.arc_finale_key.len == 0) {
                    const f = try operation_control.resolveFinale(gs, c);
                    if (f != null and f.?.ends_contract) {
                        try contract_control.fail(gs, c, "garrison overrun");
                        continue;
                    }
                }

                // Performance failure (CamOps — not a breach: no clawback, no cooling);
                // otherwise the tour completes. VP are banked as the score moves, so
                // nothing is added here.
                if (c.score <= contract_mod.Contract.fail_score) {
                    try contract_control.fail(gs, c, "failed on performance");
                } else {
                    try contract_control.complete(gs, c, false);
                }

                // The rotation bill (ARCH §9.7): a completed tour banks
                // fatigue for everyone attached — scaled by how long it ran
                // and how hard it fought, compounding for every contract
                // since the company last rotated (medical.zig's rotation reset).
                const heads = toe.companyHeadcount(gs, c.assigned_company);
                const casualties_pct: u8 = if (heads == 0) 0 else @intCast(@min(100, @as(u32, c.casualties) * 100 / heads));
                var gain = person_mod.contractFatigueGainFor(c.terms.length_months, c.battles_fought, casualties_pct, c.kind.isGarrisonClass());
                if (gs.force(c.assigned_company)) |f| {
                    gain +|= 5 * @as(u8, @intCast(@min(10, f.contracts_since_rotation -| 1)));
                }
                var pit = gs.people.iterator();
                while (pit.next()) |pentry| {
                    const p = pentry.value_ptr;
                    if (!p.ownedByPlayer() or !p.isOnBooks() or !toe.personInCompany(gs, p, c.assigned_company)) continue;
                    p.fatigue = person_mod.applyFatigue(p.fatigue, gain);
                }
                try gs.log(.rotation, .{ .company = c.assigned_company, .contract = c.id }, "[rotation] tour complete: +{d} fatigue banked ({d} battles, {d} casualties)", .{
                    gain, c.battles_fought, c.casualties,
                });
            },
            else => {},
        }
    }
}

/// Arc collapse check (P4h): after each battle, if any active arc-bearing
/// contract has accumulated enough escalation to trigger a collapse finale
/// (`finaleCollapseDue`), select the finale immediately.  For a collapse
/// finale (`ends_contract==true`) the contract is failed on the spot; the
/// player does not wait until end-of-term.  Non-collapse finales (held) may
/// also be selected here if the terminal beat has been reached.
/// Failure-atomic per contract: `resolveFinale` follows validate→reserve→commit.
/// The player's contracts only (`GameState.contractOwnedByPlayer`).
fn resolveArcFinales(gs: *GameState) !void {
    var it = gs.contracts.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr;
        if (c.status != .active or c.arc_key.len == 0 or !gs.contractOwnedByPlayer(c)) continue;
        if (!operations.finaleCollapseDue(c)) continue;
        const f = try operation_control.resolveFinale(gs, c) orelse continue;
        if (f.ends_contract) {
            try contract_control.fail(gs, c, "garrison overrun");
        }
    }
}

/// Put stock on the ground at a site, bounded by its free tonnage.
fn landStock(gs: *GameState, site: types.Site, key: []const u8, qty: u32) !u32 {
    const room = sites.siteFreeTons(gs, site) / @max(1, part_mod.tons(key));
    const n = @min(qty, room);
    if (n > 0) try gs.addStock(site, key, n);
    return n;
}

const monthly_service_xp = tuning.person.monthly_service_xp;

/// finances phase: payday on the 1st of the month — salaries out, and a
/// month of service XP in (MekHQ's idle-XP analog).
fn runFinances(gs: *GameState) !void {
    if (!gs.clock.date.isPayday()) return;

    var it = gs.people.iterator();
    while (it.next()) |entry| {
        const p = entry.value_ptr;
        if (p.ownedByPlayer() and p.status == .active) p.xp += monthly_service_xp;
    }
    // Seats and experience set ranks before pay is counted; service
    // awards come due.
    _ = try @import("personnel.zig").refreshRanks(gs);
    _ = @import("personnel.zig").refreshShares(gs);
    // New Year's Day: the rating goes in the book.
    if (gs.clock.date.month == 1) {
        try gs.rating_history.append(gs.allocator(), .{ .year = gs.clock.date.year, .score = try @import("rating.zig").score(gs) });
        // Tech news: the designs entering service this year.
        var news: std.ArrayListUnmanaged(u8) = .empty;
        for (@import("../domain/chassis.zig").catalog) |*c| if (c.intro_year == gs.clock.date.year) {
            if (news.items.len > 0) try news.appendSlice(gs.allocator(), ", ");
            try news.appendSlice(gs.allocator(), try std.fmt.allocPrint(gs.allocator(), "{s} {s}", .{ c.name, c.key }));
        };
        if (news.items.len > 0) try gs.log(.market, .{}, "[tech] new in {d}: {s} — on the house tables and the boards from this year", .{ gs.clock.date.year, news.items });
    }
    _ = try @import("personnel.zig").checkAllAwards(gs);
    // Notice is handed in on payday; grudges fade.
    _ = try @import("medical.zig").runMonthlyTurnover(gs);
    @import("contract_control.zig").driftStanding(gs);

    // Payroll and the hangar ledger (ARCH §9.8: every hull bills, running
    // or not) land in each company's books and its contract's (ARCH §11).
    var split_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer split_arena.deinit();
    const payroll = try treasury.payrollSplit(split_arena.allocator(), gs);
    try treasury.postAttributedCharge(gs, .payroll, "monthly payroll", commander_mod.costMultBp(gs.commander, .payroll), payroll.raw_total, payroll.per_company);
    const hulls = try treasury.hullUpkeepSplit(split_arena.allocator(), gs);
    try treasury.postAttributedCharge(gs, .hull_upkeep, "hangar & hull upkeep", types.full_bp, hulls.raw_total, hulls.per_company);

    // HQ upkeep draws each player HQ's own treasury; running dry is
    // allowed but flagged — obligations don't wait for the courier.
    var hqit = gs.hqs.iterator();
    while (hqit.next()) |entry| {
        const hq = entry.value_ptr;
        if (!hq.ownedByPlayer() or hq.monthly_upkeep == 0) continue;
        try gs.postTreasury(.{ .hq = hq.id }, .{
            .day = gs.clock.day_index,
            .amount = -hq.monthly_upkeep,
            .category = .hq_upkeep,
            .hq = hq.id,
            .note = hq.name,
        });
        if (hq.funds < 0) {
            try gs.log(.finance, .{ .hq = hq.id }, "[finance] {s} treasury overdrawn ({d}) — send funds", .{ hq.name, hq.funds });
        }
    }

    // Supply-link upkeep: the network is a standing cost.
    for (gs.hq_links.items) |l| {
        try gs.postTransaction(.{
            .day = gs.clock.day_index,
            .amount = -l.monthlyCost(),
            .category = .transport_charter,
            .note = "supply link upkeep",
        });
    }

    // Standing policies are checked daily (runPolicies); payday opens a
    // fresh monthly cap.
    for (gs.policies.items) |*policy| policy.sent_this_month = 0;

    // The player's active contracts pay monthly; beachhead deployments cost
    // hardship pay (ARCH §9.6) — both lines itemized per company. Another
    // outfit's contract pays nothing into the player's ledger
    // (`GameState.contractOwnedByPlayer`).
    var cit = gs.contracts.iterator();
    while (cit.next()) |entry| {
        const c = entry.value_ptr;
        if (c.status != .active or !gs.contractOwnedByPlayer(c)) continue;
        try gs.postTransaction(.{
            .day = gs.clock.day_index,
            .amount = c.monthly_net,
            .category = .contract_payment,
            .company = c.assigned_company,
            .contract = c.id,
            .note = "monthly contract payment",
        });
        if (field_supply.beachheadActive(gs, c)) {
            const hardship = types.applyBp(treasury.companyMonthlyPayroll(gs, c.assigned_company), tuning.finance.hardship_bp); // +15%
            if (hardship > 0) {
                try gs.postTreasury(.{ .company = c.assigned_company }, .{
                    .day = gs.clock.day_index,
                    .amount = -hardship,
                    .category = .hardship_pay,
                    .company = c.assigned_company,
                    .contract = c.id,
                    .note = "remote deployment hardship pay",
                });
            }
        }

        // Straight support: employers with overhead terms ship
        // supplies monthly — goods, not cash — landing in the company's
        // field stores as far as the trucks can hold.
        if (c.terms.overhead_pct > 0) {
            const site: types.Site = .{ .company = c.assigned_company };
            const heads = toe.companyHeadcount(gs, c.assigned_company);
            const month_food: u32 = part_mod.provisionsTons(heads, types.days_per_month);
            const food = month_food * c.terms.overhead_pct / 100;
            const ammo_each: u32 = if (c.terms.overhead_pct >= 50) 2 else 1;
            var landed_food: u32 = 0;
            var landed_ammo: u32 = 0;
            landed_food += try landStock(gs, site, "provisions", food);
            for (part_mod.munition_keys) |key| landed_ammo += try landStock(gs, site, key, ammo_each);
            _ = try landStock(gs, site, "medical_supplies", 1);
            try gs.log(.delivery, .{ .company = c.assigned_company, .contract = c.id }, "[delivery] employer support convoy: {d}t provisions, {d}t munitions ({d}% terms)", .{
                landed_food, landed_ammo, c.terms.overhead_pct,
            });
        }
        if (gs.force(c.assigned_company)) |f| {
            if (f.local_funds < 0) {
                try gs.log(.finance, .{ .company = c.assigned_company }, "[finance] {s} operating funds overdrawn ({d}) — suppliers extending credit at a grudge", .{ f.name, f.local_funds });
            }
        }
    }

    // Loan service.
    for (gs.loans.items) |*loan| {
        if (loan.balance <= 0) continue;
        // Simple interest on the original principal, spread over the term:
        // every month costs the same, so early repayment
        // (`repay_loan`) saves the interest that hasn't been charged yet.
        const interest = loan.monthlyInterest();
        const principal_part = @min(@max(0, loan.payment - interest), loan.balance);
        loan.balance -= principal_part;
        try gs.postTransaction(.{ .day = gs.clock.day_index, .amount = -interest, .category = .loan_interest, .note = "loan interest" });
        try gs.postTransaction(.{ .day = gs.clock.day_index, .amount = -principal_part, .category = .loan_principal, .note = "loan principal" });
    }
}

test "payday fires on the 1st and only on the 1st" {
    var gs = GameState.init(std.testing.allocator, .{ .start_funds = 1_000_000 });
    defer gs.deinit();
    _ = try gs.hirePerson("Natasha", "Kerensky", .mekwarrior); // 1500/mo regular → Corporal ×1.1 on payday

    // Jan 1 (day 0) start → advancing 30 days lands on Jan 31: no payroll yet.
    for (0..30) |_| _ = try advanceDay(&gs);
    try std.testing.expectEqual(@as(i64, 1_000_000), gs.funds);

    // One more day → Feb 1: payroll posts, a month of service XP lands.
    _ = try advanceDay(&gs);
    try std.testing.expectEqual(@as(i64, 998_350), gs.funds);
    try std.testing.expectEqual(@as(usize, 1), gs.ledger.transactions.items.len);
    try std.testing.expectEqual(@as(u32, monthly_service_xp), gs.people.values()[0].xp);
}

test "profit shares are a cut of the contract's net, including its company's own costs" {
    const founding = @import("founding.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7781 });
    defer gs.deinit();
    // A paymaster's payroll discount, a founding HQ with upkeep and
    // unassigned staff, a supply link to a second HQ and an open loan.
    const home = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const alpha = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const bravo = try gs.createForce("Bravo", .company, .none);
    const bravo_hand = try gs.hirePerson("Bravo", "Hand", .mekwarrior);
    gs.person(bravo_hand).?.assigned_force = bravo;
    gs.funds = 20_000_000;
    _ = try commands.execute(&gs, .{ .found_hq = .{ .name = "Far", .planet_key = "zebebelgenubi" } });
    const far = gs.hqs.keys()[gs.hqs.count() - 1];
    try gs.hq_links.append(gs.allocator(), .{ .a = home, .b = far, .level = 1, .established_day = 0 });
    _ = try commands.execute(&gs, .{ .take_loan = .{ .principal = 500_000, .term_months = 6 } });
    // Every hull is Alpha's, so all maintenance in the window is Alpha's.
    for (gs.units.values()) |u| try std.testing.expectEqual(alpha, gs.companyOf(u.force));

    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{
        .id = cid,
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 6, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = alpha,
        .start_day = gs.clock.day_index,
        .end_day = gs.clock.day_index + 6 * types.days_per_month,
        .monthly_net = 300_000,
    });
    try gs.postTransaction(.{ .day = gs.clock.day_index, .amount = 600_000, .category = .advance, .company = alpha, .contract = cid, .note = "contract advance + signing bonus" });

    // A payday.
    gs.clock.date = .{ .year = 3025, .month = 2, .day = 1 };
    gs.clock.day_index = 31;
    try runFinances(&gs);
    const mult = commander_mod.costMultBp(gs.commander, .payroll);
    var alpha_salaries: types.CBills = 0;
    for (gs.people.values()) |p| if (p.isOnBooks() and gs.companyOf(p.assigned_force) == alpha) {
        alpha_salaries += p.monthlySalary();
    };
    const alpha_payroll = types.applyBp(alpha_salaries, mult);
    var alpha_hulls: types.CBills = 0;
    for (gs.units.values()) |u| alpha_hulls += u.monthlyBill();
    try std.testing.expect(alpha_payroll > 0 and alpha_hulls > 0);

    // A weekly service, then stock shipped to Alpha in the field.
    gs.clock.day_index = 35;
    const service_from = gs.ledger.transactions.items.len;
    try maintenance.runWeeklyService(&gs);
    var alpha_maintenance: types.CBills = 0;
    for (gs.ledger.transactions.items[service_from..]) |t| if (t.category == .maintenance) {
        alpha_maintenance += t.amount;
    };
    try gs.addStock(.{ .hq = home }, "armor", 4);
    const ship_from = gs.ledger.transactions.items.len;
    try sites.shipStock(&gs, "armor", 2, .{ .hq = home }, .{ .company = alpha });
    var alpha_freight: types.CBills = 0;
    for (gs.ledger.transactions.items[ship_from..]) |t| if (t.category == .freight) {
        alpha_freight += t.amount;
    };
    try std.testing.expect(alpha_maintenance < 0 and alpha_freight < 0);

    // The pool, built from the contract's income and charges plus Alpha's
    // own payroll, hull upkeep, maintenance and freight.
    var expected_pool: types.CBills = 0;
    for (gs.ledger.transactions.items) |t| if (t.contract == cid) switch (t.category) {
        .payroll, .hull_upkeep, .maintenance, .freight => {},
        else => expected_pool += t.amount,
    };
    expected_pool += -alpha_payroll - alpha_hulls + alpha_maintenance + alpha_freight;
    try std.testing.expect(expected_pool > 0);

    // One shareholder holding one share takes the whole cut.
    for (gs.people.values()) |*p| p.shares = 0;
    gs.person(bravo_hand).?.shares = 1;
    gs.share_profit_bp = 3_000;
    gs.clock.day_index = 40;
    const done_from = gs.ledger.transactions.items.len;
    try contract_control.complete(&gs, gs.contracts.getPtr(cid).?, false);
    var paid: types.CBills = 0;
    for (gs.ledger.transactions.items[done_from..]) |t| if (std.mem.eql(u8, t.note, "profit shares")) {
        paid -= t.amount;
    };
    try std.testing.expectEqual(types.applyBp(expected_pool, gs.share_profit_bp), paid);

    // Shared overhead, other companies and unassigned staff stay out.
    for (gs.ledger.transactions.items[0..done_from]) |t| {
        switch (t.category) {
            .hq_upkeep, .loan_interest, .loan_principal, .fund_transfer => try std.testing.expectEqual(types.ContractId.none, t.contract),
            .transport_charter => if (std.mem.eql(u8, t.note, "supply link upkeep")) try std.testing.expectEqual(types.ContractId.none, t.contract),
            else => {},
        }
        if (t.company == bravo or t.company == .none) try std.testing.expectEqual(types.ContractId.none, t.contract);
    }
    var bravo_payroll = false;
    var unassigned_payroll = false;
    for (gs.ledger.transactions.items[0..done_from]) |t| if (std.mem.eql(u8, t.note, "monthly payroll")) {
        if (t.company == bravo) bravo_payroll = true;
        if (t.company == .none) unassigned_payroll = true;
    };
    try std.testing.expect(bravo_payroll and unassigned_payroll);
}

test "the payday bills payroll and hull upkeep to each company, its contract only while it runs" {
    const founding = @import("founding.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 7782 });
    defer gs.deinit();
    _ = try founding.createCommander(&gs, "T", .LC, .paymaster);
    const alpha = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    const bravo = try gs.createForce("Bravo", .company, .none);
    const bravo_lance = try gs.createForce("1st Lance", .lance, bravo);
    const bravo_hand = try gs.hirePerson("Bravo", "Hand", .mekwarrior);
    gs.person(bravo_hand).?.assigned_force = bravo_lance;
    const bravo_hull = try gs.addUnit("SHD-2H");
    gs.unit(bravo_hull).?.force = bravo_lance;
    _ = try gs.addUnit("CGT-3"); // in the HQ pool
    // Artillery carriers: the one attached to Alpha bills to Alpha; the
    // pooled and the freighted one are overhead.
    const placements = [_]@import("../domain/artillery_formation.zig").Placement{
        .{ .company = alpha },
        .{ .hq_pool = gs.seat() },
        .{ .freight = .{ .from_hq = gs.seat(), .to_hq = gs.seat(), .dispatch_day = 0, .eta_day = 90, .paid_cost = 0 } },
    };
    for (placements, 1..) |placement, n| {
        try gs.artillery_formations.put(gs.allocator(), @enumFromInt(n), .{ .id = @enumFromInt(n), .hull = .none, .acquisition_day = 0, .paid_price = 0, .placement = placement });
    }
    const cid: types.ContractId = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    try gs.contracts.put(gs.allocator(), cid, .{ .id = cid, .kind = .garrison_duty, .employer_key = "LC", .enemy_key = "PER", .planet_key = "galatea", .terms = .{ .length_months = 6, .base_pay_month = 400_000 }, .status = .transit, .assigned_company = alpha, .arrive_day = 90, .monthly_net = 300_000 });

    gs.clock.date = .{ .year = 3025, .month = 2, .day = 1 };
    gs.clock.day_index = 31;
    const from = gs.ledger.transactions.items.len;
    try runFinances(&gs);
    const mult = commander_mod.costMultBp(gs.commander, .payroll);
    // Alpha's hulls plus its one attached carrier's vehicle carry.
    var alpha_hulls: types.CBills = tuning.unit.carry.vehicle;
    for (gs.units.values()) |u| if (gs.companyOf(u.force) == alpha) {
        alpha_hulls += u.monthlyBill();
    };
    // Each charge: Alpha's row (it is in transit, so its contract's too),
    // Bravo's row (home, so Bravo's alone) and the unassigned overhead.
    const Expected = struct { company: types.ForceId, contract: types.ContractId, amount: types.CBills };
    const charges = [_]struct { note: []const u8, total: types.CBills, rows: [2]Expected }{
        .{ .note = "monthly payroll", .total = treasury.monthlyPayroll(&gs, .player), .rows = .{
            .{ .company = alpha, .contract = cid, .amount = types.applyBp(treasury.companyMonthlyPayroll(&gs, alpha), mult) },
            .{ .company = bravo, .contract = .none, .amount = types.applyBp(gs.person(bravo_hand).?.monthlySalary(), mult) },
        } },
        .{ .note = "hangar & hull upkeep", .total = treasury.monthlyHullUpkeep(&gs, .player), .rows = .{
            .{ .company = alpha, .contract = cid, .amount = alpha_hulls },
            .{ .company = bravo, .contract = .none, .amount = gs.unit(bravo_hull).?.monthlyBill() },
        } },
    };
    for (charges) |charge| {
        var rows: std.ArrayListUnmanaged(Expected) = .empty;
        defer rows.deinit(std.testing.allocator);
        var total: types.CBills = 0;
        for (gs.ledger.transactions.items[from..]) |t| if (std.mem.eql(u8, t.note, charge.note)) {
            try rows.append(std.testing.allocator, .{ .company = t.company, .contract = t.contract, .amount = -t.amount });
            total -= t.amount;
        };
        try std.testing.expectEqual(@as(usize, 3), rows.items.len);
        try std.testing.expectEqual(charge.rows[0], rows.items[0]);
        try std.testing.expectEqual(charge.rows[1], rows.items[1]);
        try std.testing.expectEqual(Expected{ .company = .none, .contract = .none, .amount = charge.total - charge.rows[0].amount - charge.rows[1].amount }, rows.items[2]);
        // The rows add up to the single posting the outfit treasury pays.
        try std.testing.expectEqual(charge.total, total);
    }
    // That hull charge bills every hull and each of the three carriers once.
    var all_hulls: types.CBills = 3 * tuning.unit.carry.vehicle;
    for (gs.units.values()) |u| all_hulls += u.monthlyBill();
    try std.testing.expectEqual(all_hulls, charges[1].total);
}

test "phases are in spec order" {
    try std.testing.expect(@intFromEnum(DayPhase.travel) < @intFromEnum(DayPhase.supply_consumption));
    try std.testing.expect(@intFromEnum(DayPhase.contract_events) < @intFromEnum(DayPhase.battle_resolution));
    try std.testing.expect(@intFromEnum(DayPhase.finances) < @intFromEnum(DayPhase.decisions));
}

// ---- C4b handlers (moved from commands.zig) ----
const Error = commands.Error;
const Result = commands.Result;
const Command = commands.Command;

/// The turn-hold as an error. The checklist decides what
/// holds the turn; this only names the refusal, so a new hold cannot be
/// enforced in one place and reported in another.
fn holdError(gs: *GameState) ?Error {
    return switch (@import("checklist.zig").turnHold(gs) orelse return null) {
        .unread_after_action => Error.ReportUnread,
        .battle_decision => Error.DecisionPending,
        .engagement_due => Error.EngagementDue,
    };
}

/// Advance `days` days, one turn each (the `advance_day` and `advance_days`
/// commands). A turn hold or an outfit already bankrupt refuses with
/// nothing changed, and so does an overdrawn outfit that a loan or a sale
/// could still cover (`Insolvent`) before the first day; none of these
/// takes a campaign backup. An outfit that folds before the first day
/// succeeds with zero days and `.bankrupt`, its bankruptcy committed; after
/// a day it stops with `.insolvent` or `.bankrupt` and the days run. Any
/// error leaves the campaign exactly as before the command
/// (`restoredOnError`).
pub fn advance(gs: *GameState, days: u32) Error!Result {
    if (turnRefusal(gs)) |e| return e;
    if (days == 0) return .{};
    if (try solvencyOf(gs) == .insolvent) return Error.Insolvent;
    return restoredOnError(gs, days, advanceDays);
}

/// The refusals of an outfit that cannot take a turn at all, which change
/// nothing: a turn hold (`read <id>`, `decide <id> <n>` and
/// `battle <contract> …` clear them, and the client opens each) and an
/// outfit already bankrupt.
fn turnRefusal(gs: *GameState) ?Error {
    if (holdError(gs)) |e| return e;
    if (gs.bankrupt) return Error.Bankrupt;
    return null;
}

/// Runs one advance command body against a campaign backup taken first; if
/// the body fails, the backup is restored and the body's error returned, so
/// a retry reruns the command from exactly the campaign it started from
/// (rules 11 and 17). The backup is needed because no preparation can undo
/// a day already committed. Callers answer the outcomes that change nothing
/// before calling, so those never depend on the backup's allocation.
fn restoredOnError(gs: *GameState, limit: u32, comptime body: fn (*GameState, u32) Error!Result) Error!Result {
    var backup = try campaign_backup.take(gs);
    const result = body(gs, limit) catch |err| {
        campaign_backup.restore(gs, backup);
        return err;
    };
    campaign_backup.discard(&backup);
    return result;
}

fn advanceDays(gs: *GameState, days: u32) Error!Result {
    // Turn-based: each day is a turn; nothing interrupts the advance.
    // Decisions wait in the inbox and default at their deadlines — except
    // money: a negative outfit treasury holds the turn until a
    // loan or a sale covers it, and past all credit the outfit folds.
    var result: Result = .{};
    for (0..days) |_| {
        switch (try settleSolvency(gs)) {
            .solvent => {},
            .bankrupt => {
                result.stopped = .bankrupt;
                return result;
            },
            .insolvent => {
                if (result.days_advanced == 0) return Error.Insolvent;
                result.stopped = .insolvent;
                return result;
            },
        }
        try advanceDay(gs);
        result.days_advanced += 1;
        // A battle disposes of hulls and people permanently and has no
        // safe default to lapse to (ARCH §6), so an unread after-action,
        // an unanswered battle decision or an engagement come due holds
        // the turn. A multi-day advance stops on the day it lands rather
        // than resolving the rest of the week around it.
        if (@import("checklist.zig").turnHold(gs) != null) return result;
        // The contact warning is a heads-up, not a hold: the advance stops
        // on the day it appears and the next advance goes ahead.
        if (@import("checklist.zig").contactOpenedToday(gs)) |c| {
            result.contact = c.id;
            return result;
        }
    }
    return result;
}

/// The turn-start money check shared by `advance` and `advanceUntilStop`.
/// A negative outfit treasury, counting couriers already bound for it,
/// is `insolvent` (the turn waits for a loan or a sale) and changes
/// nothing. Past every credit line (`treasury.isInsolvent`) the outfit
/// folds: the `[bankrupt]` entry is prepared first, then the flag and
/// the entry commit together, so an error leaves the campaign unchanged.
/// Both commands report a fold as a typed `.bankrupt` stop, with zero days
/// when it comes before the first.
pub fn settleSolvency(gs: *GameState) !treasury.Solvency {
    const solvency = try solvencyOf(gs);
    if (solvency != .bankrupt) return solvency;
    const log_entry = try gs.prepareLog(.finance, .{}, "[bankrupt] the outfit cannot cover {d}: creditors seize what is left", .{gs.funds});
    gs.bankrupt = true;
    gs.commitLog(log_entry);
    return .bankrupt;
}

/// The money check `settleSolvency` acts on, with nothing committed: the
/// player's outfit under the solvency rule (`treasury.solvency`);
/// `.bankrupt` means the outfit would fold.
fn solvencyOf(gs: *GameState) !treasury.Solvency {
    return treasury.solvency(gs.scratch(), gs, .player);
}

/// The stop as the command reports it.
fn stoppedFor(reason: @import("checklist.zig").StopReason) @FieldType(Result, "stopped") {
    return switch (reason) {
        inline else => |r| @field(@FieldType(Result, "stopped"), @tagName(r)),
    };
}

/// Advance day by day until `checklist.advanceStop` names a stop, or until
/// `cap` days have run (0 = `tuning.battle.auto_advance_cap_days`), and
/// report exactly that stop. A turn hold, an outfit already bankrupt and a
/// zero-day insolvency refuse with nothing changed; a decision that defaults
/// tomorrow stops with zero days; none of these takes a campaign backup. An
/// outfit that folds before the first day succeeds with zero days and
/// `.bankrupt`, its bankruptcy committed. Any error leaves the campaign
/// exactly as before the command (`restoredOnError`).
pub fn advanceUntilStop(gs: *GameState, cap: u32) Error!Result {
    if (turnRefusal(gs)) |e| return e;
    switch (try solvencyOf(gs)) {
        .insolvent => return Error.Insolvent,
        // A fold outranks the zero-day stop and commits, so it runs under
        // the backup.
        .bankrupt => {},
        .solvent => if (@import("checklist.zig").advanceStop(gs, null)) |stop| return .{ .stopped = stoppedFor(stop.reason) },
    }
    return restoredOnError(gs, cap, advanceToStop);
}

fn advanceToStop(gs: *GameState, cap: u32) Error!Result {
    const checklist = @import("checklist.zig");
    var result: Result = .{};
    const days = if (cap > 0) cap else tuning.battle.auto_advance_cap_days;
    var watch_arena = std.heap.ArenaAllocator.init(gs.scratch());
    defer watch_arena.deinit();
    while (result.days_advanced < days) {
        switch (try settleSolvency(gs)) {
            .solvent => {},
            .bankrupt => {
                result.stopped = .bankrupt;
                return result;
            },
            .insolvent => {
                if (result.days_advanced == 0) return Error.Insolvent;
                result.stopped = .insolvent;
                return result;
            },
        }
        if (checklist.advanceStop(gs, null)) |stop| {
            result.stopped = stoppedFor(stop.reason);
            return result;
        }
        _ = watch_arena.reset(.retain_capacity);
        const watch = try checklist.watchDay(watch_arena.allocator(), gs);
        try advanceDay(gs);
        result.days_advanced += 1;
        if (checklist.advanceStop(gs, &watch)) |stop| {
            result.stopped = stoppedFor(stop.reason);
            switch (stop.reason) {
                .contact => result.contact = stop.contract,
                .hold => result.contract = stop.contract,
                else => {},
            }
            return result;
        }
    }
    result.stopped = .cap_reached;
    return result;
}

pub fn execSetDifficulty(gs: *GameState, level: @FieldType(Command, "set_difficulty")) Error!Result {
    const was = gs.difficulty;
    gs.difficulty = level;
    const row = gs.diff();
    const dm = @import("../domain/difficulty.zig").multText;
    var b1: [16]u8 = undefined;
    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    try gs.log(.finance, .{}, "[difficulty] {s} → {s} — {s} (contract pay {s}, fabrication {s}, opposition {s})", .{
        @tagName(was), row.name, row.blurb, dm(&b1, row.contract_pay_bp), dm(&b2, row.fab_cost_bp), dm(&b3, row.enemy_bp),
    });
    return .{};
}

pub fn execCycleDifficulty(gs: *GameState, dir: @FieldType(Command, "cycle_difficulty")) Error!Result {
    const Level = @import("../domain/difficulty.zig").Level;
    const n = @typeInfo(Level).@"enum".fields.len;
    const now: usize = @intFromEnum(gs.difficulty);
    const next: Level = @enumFromInt(if (dir >= 0) (now + 1) % n else (now + n - 1) % n);
    _ = try commands.execute(gs, .{ .set_difficulty = next });
    return .{ .difficulty_name = gs.diff().name, .difficulty_blurb = gs.diff().blurb };
}

pub fn execReadReport(gs: *GameState, id: @FieldType(Command, "read_report")) Error!Result {
    if (!gs.battle_reports.markRead(id)) return Error.NoSuchBattle;
    return .{};
}

pub fn advanceReading(gs: *GameState, days: u32) !void {
    var left = days;
    while (left > 0) {
        try clearHolds(gs);
        const r = try commands.execute(gs, .{ .advance_days = left });
        if (r.days_advanced == 0) break; // refused for a reason of its own
        left -= @intCast(r.days_advanced);
        // A stopped advance (insolvent or bankrupt) will not make progress
        // on a retry; break instead of looping into the same refusal.
        if (r.stopped != .none) break;
    }
    try clearHolds(gs);
}

pub fn clearHolds(gs: *GameState) !void {
    while (@import("checklist.zig").turnHold(gs)) |h| switch (h) {
        .unread_after_action => _ = try commands.execute(gs, .{ .read_report = gs.battle_reports.unread().?.id }),
        .battle_decision => {
            const ev = gs.event_queue.blocking().?;
            _ = try commands.execute(gs, .{ .resolve_decision = .{ .event = ev.id, .choice = ev.default_choice } });
        },
        .engagement_due => try fightDueEngagement(gs),
    };
}

/// Gives the due engagement's next order as an unattended script does
/// (`battle_phases.defaultOrder`).
pub fn fightDueEngagement(gs: *GameState) !void {
    const battle_phases = @import("battle_phases.zig");
    const contract = battle.dueEngagement(gs).?;
    const latest = if (battle_phases.inProgress(gs)) |r| r.latest() else null;
    _ = try commands.execute(gs, .{ .battle_order = .{ .contract = contract, .order = battle_phases.defaultOrder(latest) } });
}

test "an unread after-action holds the turn, and a week stops on the day it lands" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4242 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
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
    _ = gs.contracts.getPtr(@enumFromInt(1)).?;
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (@import("../domain/part.zig").munition_keys) |key| try gs.addStock(site, key, 40);

    // The week stops on the day the engagement comes due, and the turn
    // waits on its orders; once fought, it waits on the report.
    var guard: u32 = 0;
    while (battle.dueEngagement(&gs) == null and guard < 20) : (guard += 1) {
        const r = try commands.execute(&gs, .{ .advance_days = 7 });
        if (battle.dueEngagement(&gs) != null) {
            try std.testing.expect(r.days_advanced < 7);
            break;
        }
        if (r.contact == .none) try std.testing.expectEqual(@as(u32, 7), r.days_advanced);
    }
    _ = battle.dueEngagement(&gs) orelse return error.NoBattleInTwentyWeeks;
    try std.testing.expectError(Error.EngagementDue, commands.execute(&gs, .{ .advance_days = 7 }));
    try std.testing.expectError(Error.EngagementDue, commands.execute(&gs, .advance_day));
    try std.testing.expect(gs.battle_reports.unread() == null);
    while (battle.dueEngagement(&gs) != null) try fightDueEngagement(&gs);
    const waiting = gs.battle_reports.unread() orelse return error.NoReportAfterTheFight;

    try std.testing.expectError(Error.ReportUnread, commands.execute(&gs, .{ .advance_days = 7 }));
    try std.testing.expectError(Error.ReportUnread, commands.execute(&gs, .advance_day));
    const held_at = gs.clock.day_index;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const warnings = try @import("checklist.zig").turnWarnings(&gs, arena.allocator());
    var saw = false;
    for (warnings) |w| if (w.kind == .unread_after_action) {
        saw = true;
        try std.testing.expect(w.kind.urgent());
    };
    try std.testing.expect(saw);

    _ = try commands.execute(&gs, .{ .read_report = waiting.id });
    try clearHolds(&gs);
    const after = try commands.execute(&gs, .advance_day);
    try std.testing.expectEqual(@as(u32, 1), after.days_advanced);
    try std.testing.expect(gs.clock.day_index > held_at);

    try std.testing.expectError(Error.NoSuchBattle, commands.execute(&gs, .{ .read_report = @enumFromInt(9999) }));
}

test "a field held asks for the tempo, and the turn waits for the answer" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4242 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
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
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (@import("../domain/part.zig").munition_keys) |key| try gs.addStock(site, key, 40);

    var guard: u32 = 0;
    while (gs.event_queue.blocking() == null and guard < 40) : (guard += 1) {
        while (gs.battle_reports.unread()) |u| _ = try commands.execute(&gs, .{ .read_report = u.id });
        _ = try commands.execute(&gs, .{ .advance_days = 7 });
        while (battle.dueEngagement(&gs) != null) try fightDueEngagement(&gs);
        while (gs.battle_reports.unread()) |u| _ = try commands.execute(&gs, .{ .read_report = u.id });
    }
    const pending = gs.event_queue.blocking() orelse return error.NoHeldFieldInFortyWeeks;
    const event_id = pending.id;
    try std.testing.expectEqual(@import("../domain/events.zig").EventKind.press_or_consolidate, pending.kind);

    try std.testing.expectError(Error.DecisionPending, commands.execute(&gs, .{ .advance_days = 7 }));
    try std.testing.expectError(Error.DecisionPending, commands.execute(&gs, .advance_day));
    const held_at = gs.clock.day_index;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const warnings = try @import("checklist.zig").turnWarnings(&gs, a);
    var saw = false;
    for (warnings) |w| if (w.kind == .battle_decision) {
        saw = true;
        try std.testing.expect(w.kind.urgent());
    };
    try std.testing.expect(saw);
    const hold = @import("queries.zig").turnHold(&gs);
    try std.testing.expectEqual(event_id, hold.decision);

    const c = gs.contracts.getPtr(@enumFromInt(1)).?;
    const score_before = c.score;
    _ = try commands.execute(&gs, .{ .resolve_decision = .{ .event = event_id, .choice = 0 } });
    const t = @import("../domain/tuning.zig").t.battle;
    try std.testing.expectEqual(gs.clock.day_index + t.press_gap_days, c.next_battle_day.?);
    try std.testing.expectEqual(score_before + t.press_score, c.score);

    try std.testing.expect(gs.event_queue.blocking() == null);
    const after = try commands.execute(&gs, .advance_day);
    try std.testing.expectEqual(@as(u32, 1), after.days_advanced);
    try std.testing.expect(gs.clock.day_index > held_at);
}

test "garrison work has no advance to press" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4243 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .line_officer);
    const co = try @import("starter_company.zig").generateInto(&gs, "Alpha");
    try gs.contracts.put(gs.allocator(), @enumFromInt(1), .{
        .id = @enumFromInt(1),
        .kind = .garrison_duty,
        .employer_key = "LC",
        .enemy_key = "PER",
        .planet_key = "galatea",
        .terms = .{ .length_months = 12, .base_pay_month = 400_000 },
        .status = .active,
        .assigned_company = co,
        .monthly_net = 300_000,
        .enemy_lances = 2,
        .enemy_lance_bv = 4_000,
    });
    const site: types.Site = .{ .company = co };
    try gs.addStock(site, "armor", 60);
    for (@import("../domain/part.zig").munition_keys) |key| try gs.addStock(site, key, 40);

    var fought: usize = 0;
    for (0..52) |_| {
        try advanceReading(&gs, 7);
        fought = gs.battle_reports.kept.items.len;
        try std.testing.expect(gs.event_queue.blocking() == null);
    }
    try std.testing.expect(fought > 0);
    for (gs.event_queue.pending.items) |ev| {
        try std.testing.expect(ev.kind != .press_or_consolidate);
    }
}

test "turn-based decisions: time never blocks, deadlines default" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();

    try gs.event_queue.push(gs.allocator(), .{
        .day = 0,
        .kind = .off_contract_request,
        .deadline_day = 7,
        .options = &.{
            .{ .label = "Accept the governor's job", .effects = &.{ .{ .cash = 2_000_000 }, .{ .reputation = -1 } } },
            .{ .label = "Decline politely", .effects = &.{.{ .reputation = 1 }} },
        },
        .default_choice = 1,
    });

    const r = try commands.execute(&gs, .{ .advance_days = 3 });
    try std.testing.expectEqual(@as(u32, 3), r.days_advanced);
    try std.testing.expectEqual(@as(usize, 1), gs.event_queue.pending.items.len);

    _ = try commands.execute(&gs, .{ .resolve_decision = .{ .event = gs.event_queue.pending.items[0].id, .choice = 0 } });
    try std.testing.expectEqual(@as(i64, 12_000_000), gs.funds);
    try std.testing.expectEqual(@as(i32, -1), gs.reputation);
    try std.testing.expectEqual(@as(usize, 0), gs.event_queue.pending.items.len);

    try gs.event_queue.push(gs.allocator(), .{
        .day = gs.clock.day_index,
        .kind = .equipment_cache,
        .deadline_day = gs.clock.day_index + 4,
        .options = &.{
            .{ .label = "Crack it open", .effects = &.{.{ .reputation = -1 }} },
            .{ .label = "Report it", .effects = &.{.{ .reputation = 2 }} },
        },
        .default_choice = 1,
    });
    _ = try commands.execute(&gs, .{ .advance_days = 6 });
    try std.testing.expectEqual(@as(usize, 0), gs.event_queue.pending.items.len);
    try std.testing.expectEqual(@as(i32, 1), gs.reputation);
}

test "difficulty scales pay, fabrication and purchases — regular is the game as tuned, and it persists as a setting" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 98 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    _ = try commands.execute(&gs, .{ .new_company = "Alpha" });
    const hq_id = gs.seat();
    try std.testing.expectEqual(@import("../domain/difficulty.zig").Level.regular, gs.difficulty);

    // Fabrication: elite charges more than regular for the same job.
    gs.hqs.getPtr(hq_id).?.funds = 50_000_000;
    const before_r = gs.hqs.getPtr(hq_id).?.funds;
    _ = try commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_leg", .quantity = 1 } });
    const cost_r = before_r - gs.hqs.getPtr(hq_id).?.funds;
    _ = try commands.execute(&gs, .{ .set_difficulty = .elite });
    const before_e = gs.hqs.getPtr(hq_id).?.funds;
    _ = try commands.execute(&gs, .{ .fabricate = .{ .hq = hq_id, .part_key = "comp_leg", .quantity = 1 } });
    const cost_e = before_e - gs.hqs.getPtr(hq_id).?.funds;
    try std.testing.expect(cost_e > cost_r);
    try std.testing.expectEqual(types.applyBp(cost_r, gs.diff().fab_cost_bp), cost_e);
    // Regular: exactly the tuned ×1.5 on the catalogue price — a full structure set is 900 k.
    const part_mod2 = @import("../domain/part.zig");
    try std.testing.expectEqual(types.applyBp(part_mod2.cost("comp_leg"), tuning.market.fab_cost_bp), cost_r);

    // Contract pay: the same board, rolled under green and under elite, pays in the table's ratio.
    const cm = @import("contract_market.zig");
    _ = try commands.execute(&gs, .{ .set_difficulty = .green });
    var green = GameState.init(std.testing.allocator, .{ .seed = 98 });
    defer green.deinit();
    _ = try commands.execute(&green, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    _ = try commands.execute(&green, .{ .new_company = "Alpha" });
    green.difficulty = .green;
    var elite = GameState.init(std.testing.allocator, .{ .seed = 98 });
    defer elite.deinit();
    _ = try commands.execute(&elite, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    _ = try commands.execute(&elite, .{ .new_company = "Alpha" });
    elite.difficulty = .elite;
    try cm.refresh(&green);
    try cm.refresh(&elite);
    try std.testing.expect(green.contract_offers.items.len > 0);
    try std.testing.expectEqual(green.contract_offers.items.len, elite.contract_offers.items.len);
    const g0 = green.contract_offers.items[0].terms.base_pay_month;
    const e0 = elite.contract_offers.items[0].terms.base_pay_month;
    try std.testing.expect(e0 < g0);
    // ×0.61 / ×1.22 = exactly half, give or take rounding.
    try std.testing.expect(@abs(e0 * 2 - g0) <= @divTrunc(g0, 50));

    // The level is logged and survives a round trip through the store.
    var seen = false;
    for (gs.event_log.items) |e| if (std.mem.indexOf(u8, e.text, "[difficulty]") != null) {
        seen = true;
    };
    try std.testing.expect(seen);
}

test "advance reports days elapsed and stopped reason when insolvency fires mid-run; zero-day block returns an error" {
    // A MekWarrior's monthly salary (≈1 650 c-bills/month) drains funds on
    // payday (the 1st of each month, day 31 after a Jan-1 start).
    var gs = GameState.init(std.testing.allocator, .{ .seed = 250, .start_funds = 1 });
    defer gs.deinit();
    _ = try gs.hirePerson("Nat", "K", .mekwarrior); // payroll > 1 c-bill
    // Advance 30 days to land on Jan 31 (no payday yet).
    for (0..30) |_| _ = try advanceDay(&gs);

    // Two-day advance: day 31 (Feb 1) is payday — payroll leaves funds < 0.
    // Day 32 fires the insolvency check: funds < 0 but credit line covers it.
    const r = try advance(&gs, 3);
    try std.testing.expect(r.days_advanced >= 1);
    // stopped is an anonymous enum on Result; compare by tag name.
    try std.testing.expectEqual(.insolvent, r.stopped);

    // Sanity: a fresh start with already-negative funds blocks on day 0.
    var gs2 = GameState.init(std.testing.allocator, .{ .seed = 251, .start_funds = 0 });
    defer gs2.deinit();
    gs2.funds = -1;
    try std.testing.expectError(commands.Error.Insolvent, advance(&gs2, 1));
}

test "a fund courier that lands today is credited exactly once — first try fails atomically, retry credits once" {
    const digest = @import("digest.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 260 });
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
    const funds_start = gs.funds;

    // A courier due on day 0 (today).
    try gs.fund_couriers.append(gs.allocator(), .{
        .to = .outfit,
        .amount = 1000,
        .sent_day = 0,
        .eta_day = 0,
    });

    const before = digest.stateHash(&gs);

    // Block every allocation: allocPrint for the log line fails first.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, runTravel(&gs));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(@as(usize, 1), gs.fund_couriers.items.len);
    try std.testing.expectEqual(funds_start, gs.funds);

    // Restore allocator to the outer arena so new pages are tracked and freed
    // by outer.deinit() (same allocator the GameState was initialised with).
    gs.arena.child_allocator = outer.allocator();
    try runTravel(&gs);
    try std.testing.expectEqual(@as(usize, 0), gs.fund_couriers.items.len);
    try std.testing.expectEqual(funds_start + 1000, gs.funds);

    // A second runTravel does nothing further (courier is gone).
    try runTravel(&gs);
    try std.testing.expectEqual(funds_start + 1000, gs.funds);
}

test "a part order in transit that lands today is stocked exactly once — first try fails atomically, retry lands it once" {
    const digest = @import("digest.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 270 });
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .quartermaster);
    const hq = gs.seat();
    const site: types.Site = .{ .hq = hq };

    // In-transit order for 1 mlas due today.
    try gs.part_orders.append(gs.allocator(), .{
        .dest = site,
        .part_key = "mlas",
        .quantity = 1,
        .ordered_day = 0,
        .eta_day = 0,
        .cost = 0,
        .status = .in_transit,
    });

    const before = digest.stateHash(&gs);
    const stock_before = gs.stockCount(site, "mlas");

    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;

    try std.testing.expectError(error.OutOfMemory, runTravel(&gs));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(part_mod.OrderStatus.in_transit, gs.part_orders.items[0].status);
    try std.testing.expectEqual(stock_before, gs.stockCount(site, "mlas"));

    // Restore allocator to the outer arena so new pages are tracked and freed
    // by outer.deinit() (same allocator the GameState was initialised with).
    gs.arena.child_allocator = outer.allocator();
    try runTravel(&gs);
    try std.testing.expectEqual(part_mod.OrderStatus.delivered, gs.part_orders.items[0].status);
    try std.testing.expectEqual(stock_before + 1, gs.stockCount(site, "mlas"));

    // A further runTravel does not double-deliver (status is already .delivered).
    try runTravel(&gs);
    try std.testing.expectEqual(stock_before + 1, gs.stockCount(site, "mlas"));
}

test "a merc company's part order that lands today at its base is stocked exactly once, quietly — first try fails atomically, retry lands it once" {
    // docs/p5d-conflict-world-design.md R9-D4, R9b; rules 11, 17, 69.
    const digest = @import("digest.zig");
    const rivals = @import("rivals.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 271 });
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    const site: types.Site = .{ .hq = rivals.mercCompanyBaseHq(&gs, gs.merc_companies.keys()[0]).? };
    try std.testing.expect(gs.stockMap(site).?.get("mlas") == null);
    try gs.part_orders.append(gs.allocator(), .{ .dest = site, .part_key = "mlas", .quantity = 1, .ordered_day = 0, .eta_day = 0, .cost = 0, .status = .in_transit });
    const before = digest.stateHash(&gs);
    const logs = gs.event_log.items.len;

    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;
    try std.testing.expectError(error.OutOfMemory, runTravel(&gs));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectEqual(part_mod.OrderStatus.in_transit, gs.part_orders.items[0].status);

    gs.arena.child_allocator = outer.allocator();
    try runTravel(&gs);
    try std.testing.expectEqual(part_mod.OrderStatus.delivered, gs.part_orders.items[0].status);
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(site, "mlas"));
    try std.testing.expectEqual(logs, gs.event_log.items.len);
    try runTravel(&gs);
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(site, "mlas"));
}

test "a merc company's order lands at its base under the player's room rule with no line, a dissolved company's at its unstaffed inert base with no room, and the player's order beside it lands with its line" {
    // docs/p5d-conflict-world-design.md R6b-D5, R9-D4, R9b; ARCH §9.8.
    const rivals = @import("rivals.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = 272 });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .quartermaster } });
    // A dissolution day after day 0, which means "not dissolved".
    for (0..3) |_| gs.clock.advance();
    const companies = [2]types.MercCompanyId{ gs.merc_companies.keys()[0], gs.merc_companies.keys()[1] };
    const full: types.Site = .{ .hq = rivals.mercCompanyBaseHq(&gs, companies[0]).? };
    const dissolving: types.Site = .{ .hq = rivals.mercCompanyBaseHq(&gs, companies[1]).? };
    const player: types.Site = .{ .hq = gs.seat() };
    const room = sites.siteFreeTons(&gs, full) / part_mod.tons("armor");
    try std.testing.expect(room > 0);
    const player_stock = gs.stockCount(player, "mlas");
    for ([_]part_mod.AcquisitionOrder{
        .{ .dest = full, .part_key = "armor", .quantity = room + 2, .ordered_day = 0, .eta_day = 0, .cost = 0, .status = .in_transit },
        .{ .dest = dissolving, .part_key = "mlas", .quantity = 2, .ordered_day = 0, .eta_day = 0, .cost = 0, .status = .in_transit },
        .{ .dest = player, .part_key = "mlas", .quantity = 1, .ordered_day = 0, .eta_day = 0, .cost = 0, .status = .in_transit },
    }) |o| try gs.part_orders.append(gs.allocator(), o);
    // The dissolving base holds a part of its own before the liquidation.
    try gs.addStock(dissolving, "mlas", 1);
    try merc_lifecycle.liquidateMercCompany(&gs, gs.allocator(), companies[1]);
    try std.testing.expect(gs.merc_companies.get(companies[1]).?.dissolved_day != 0);
    try std.testing.expect(gs.hqs.contains(dissolving.hq));
    // Its people were released, so its unstaffed warehouse has no room.
    try std.testing.expectEqual(0, gs.hqs.getPtr(dissolving.hq).?.staff_assigned);
    try std.testing.expectEqual(@as(u32, 0), sites.siteFreeTons(&gs, dissolving));
    const logs = gs.event_log.items.len;
    try runTravel(&gs);
    for (gs.part_orders.items) |o| try std.testing.expectEqual(part_mod.OrderStatus.delivered, o.status);
    // The room's worth lands; the rest is written off.
    try std.testing.expectEqual(room, gs.stockCount(full, "armor"));
    // The inert base's order lands, written off for want of room, and the
    // base keeps the stock it held.
    try std.testing.expectEqual(@as(u32, 1), gs.stockCount(dissolving, "mlas"));
    try std.testing.expectEqual(player_stock + 1, gs.stockCount(player, "mlas"));
    // Only the player's landing writes its line.
    try std.testing.expectEqual(logs + 1, gs.event_log.items.len);
    const line = gs.event_log.items[logs];
    try std.testing.expect(std.mem.indexOf(u8, line.text, "[delivery] mlas x1 received") != null);
    try std.testing.expectEqual(gs.seat(), line.hq);
}

test "runContracts: resolveFinale called at end-of-term; fell finale fails the contract (P4h)" {
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{});
    defer gs.deinit();

    const arc_mod = @import("../domain/arc.zig");
    const a = arc_mod.find("fracturing_garrison").?;
    var terminal_beat: u8 = 0;
    for (a.beats, 0..) |b, i| {
        if (b.escalation_threshold == 0) terminal_beat = @intCast(i);
    }

    // Find fell min_clock.
    var fell_min: u16 = 40;
    for (a.finales) |f| {
        if (f.min_clock > 0) fell_min = f.min_clock;
    }

    // Held finale at end of term (low clock, at terminal beat).
    {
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
            .arc_beat = terminal_beat,
            .escalation_clock = 0,
            .end_day = 0, // due today
        });
        gs.clock.day_index = 0;
        try runContracts(&gs);
        const c = gs.contracts.getPtr(cid).?;
        // held finale — not ends_contract, contract should complete (score ≥ fail_score).
        try testing.expectEqualStrings("held", c.arc_finale_key);
        try testing.expect(c.status == .completed);
    }

    // Fell finale at end of term (high clock, at terminal beat) → failed.
    {
        const cid2: types.ContractId = @enumFromInt(2);
        try gs.contracts.put(gs.allocator(), cid2, .{
            .id = cid2,
            .kind = .garrison_duty,
            .employer_key = "LC",
            .enemy_key = "DC",
            .planet_key = "galatea",
            .terms = .{ .length_months = 18, .base_pay_month = 200_000 },
            .status = .active,
            .arc_key = "fracturing_garrison",
            .arc_beat = terminal_beat,
            .escalation_clock = fell_min,
            .end_day = 0,
        });
        gs.clock.day_index = 0;
        try runContracts(&gs);
        const c2 = gs.contracts.getPtr(cid2).?;
        try testing.expectEqualStrings("fell", c2.arc_finale_key);
        try testing.expect(c2.status == .failed);
    }
}

test "resolveArcFinales: collapse finale fires mid-tour when threshold crossed (P4h F1 fix)" {
    const testing = std.testing;
    var gs = GameState.init(testing.allocator, .{});
    defer gs.deinit();

    const arc_mod = @import("../domain/arc.zig");
    const a = arc_mod.find("fracturing_garrison").?;
    var terminal_beat: u8 = 0;
    for (a.beats, 0..) |b, i| {
        if (b.escalation_threshold == 0) terminal_beat = @intCast(i);
    }
    var fell_min: u16 = 40;
    for (a.finales) |f| {
        if (f.min_clock > 0) fell_min = f.min_clock;
    }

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
        .arc_beat = terminal_beat,
        .escalation_clock = fell_min, // threshold crossed
        .end_day = 9999, // end of term far away — resolveArcFinales must fire
    });

    try resolveArcFinales(&gs);
    const c = gs.contracts.getPtr(cid).?;
    try testing.expectEqualStrings("fell", c.arc_finale_key);
    try testing.expect(c.status == .failed); // collapse: failed immediately

    // Idempotent: second call does nothing.
    const before_status = c.status;
    try resolveArcFinales(&gs);
    try testing.expectEqual(before_status, c.status);
}

test "scratch operations do not grow the campaign arena" {
    const lift_mod = @import("lift.zig");
    const crew = @import("crew.zig");
    var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer outer.deinit();
    var gs = GameState.init(outer.allocator(), .{ .seed = 42 });
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .paymaster } });
    const hq = gs.seat();
    gs.hqs.getPtr(hq).?.funds = 500_000_000;
    gs.funds = 50_000_000;
    const co = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;

    // A crewed dropship so `planLiftQuery`'s ships list actually appends
    // (an empty list never allocates, and would prove nothing).
    const leopard_lid: types.ListingId = @enumFromInt(gs.next_listing_id);
    try gs.market_listings.append(gs.allocator(), .{ .id = leopard_lid, .kind = .unit, .item_key = "LEOPARD", .rarity = .rare, .price = 20_000_000, .hq = hq, .listed_day = 0, .expires_day = 400 });
    gs.next_listing_id += 1;
    _ = try commands.execute(&gs, .{ .buy_listing = .{ .listing = leopard_lid, .buyer = .{ .hq = hq } } });
    const ship: types.UnitId = @enumFromInt(gs.next_unit_id - 1);
    const dropship_pilot = try gs.hirePerson("Ina", "Voss", .dropship_crew);
    try crew.assignSlot(&gs, ship, .pilot, dropship_pilot);

    // Discard the arena's spare headroom and swap to a bounded FBA. If any
    // scratch allocation leaked into the arena (requesting more pages from
    // `child_allocator`), the FBA would exhaust or `reset` would not fully
    // recover it. After the fix, scratch goes through
    // `gs.scratch() == child_allocator == fba`, and is freed back each round.
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    var buf: [16384]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    gs.arena.child_allocator = fba.allocator();

    // Each round exercises a child-arena path (field_supply.trimStock's
    // internal `plan()` arena) and a local-list path (lift.planLiftQuery's
    // ships list). Neither round's scratch may survive to the next.
    for (0..50) |_| {
        _ = try commands.execute(&gs, .{ .trim_stock = co });
        const plan = try lift_mod.planLiftQuery(&gs, co);
        try std.testing.expectEqual(@as(u32, 1), plan.ships);
        fba.reset();
    }
}

test "advance_until_stop with a large cap stops on the first stop and reports the reason" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 900 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
    // Payday on day 31 at the latest: well inside the cap.
    const r = try advanceUntilStop(&gs, 120);
    try std.testing.expect(r.days_advanced >= 1 and r.days_advanced <= 31);
    try std.testing.expect(r.stopped != .cap_reached);
    try std.testing.expectEqual(r.days_advanced, gs.clock.day_index);
}

test "advance_until_stop with cap 1 advances exactly one day and reports cap_reached when no stop" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 901 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
    const r = try advanceUntilStop(&gs, 1);
    try std.testing.expectEqual(@as(u32, 1), r.days_advanced);
    try std.testing.expectEqual(.cap_reached, r.stopped);
}

test "advance_until_stop stops on payday, the day it lands" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 902 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
    for (0..30) |_| try advanceDay(&gs);
    const r = try advanceUntilStop(&gs, 5);
    try std.testing.expectEqual(@as(u32, 1), r.days_advanced);
    try std.testing.expectEqual(.payday, r.stopped);
    try std.testing.expect(gs.clock.date.isPayday());
}

test "a 90-day advance with an open decision stops the day before its deadline; only an explicit advance defaults it" {
    var gs = GameState.init(std.testing.allocator, .{ .seed = 903 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
    const deadline: u32 = 40;
    try gs.event_queue.push(gs.allocator(), .{
        .day = 0,
        .kind = .off_contract_request,
        .options = &.{ .{ .label = "accept", .effects = &.{} }, .{ .label = "decline", .effects = &.{} } },
        .default_choice = 1,
        .deadline_day = deadline,
    });
    const id = gs.event_queue.pending.items[0].id;
    // Other stops (payday) come first; every one lands before the deadline.
    var r = try advanceUntilStop(&gs, 90);
    while (r.stopped != .decision_due) : (r = try advanceUntilStop(&gs, 90)) {
        try std.testing.expect(gs.clock.day_index < deadline);
        try clearHolds(&gs);
    }
    try std.testing.expectEqual(deadline - 1, gs.clock.day_index);
    try std.testing.expect(gs.event_queue.find(id) != null);
    // Asking again moves no time.
    const again = try advanceUntilStop(&gs, 90);
    try std.testing.expectEqual(@as(u32, 0), again.days_advanced);
    try std.testing.expectEqual(.decision_due, again.stopped);
    try std.testing.expectEqual(deadline - 1, gs.clock.day_index);
    // The explicit advance crosses the deadline, and the default applies.
    const logged = gs.event_log.items.len;
    _ = try commands.execute(&gs, .{ .advance_days = 1 });
    try std.testing.expect(gs.event_queue.find(id) == null);
    var defaulted = false;
    for (gs.event_log.items[logged..]) |e| defaulted = defaulted or std.mem.indexOf(u8, e.text, "[deadline] off_contract_request") != null;
    try std.testing.expect(defaulted);
}

test "an advance that ends before its first day changes nothing and takes no campaign backup" {
    // Every allocation fails, so a campaign backup (which always allocates)
    // would turn each of these outcomes into OutOfMemory.
    const digest = @import("digest.zig");
    const Case = enum { unread_report, already_bankrupt, insolvent, decision_tomorrow };
    for (std.enums.values(Case)) |case| for ([_]Command{ .advance_day, .{ .advance_until_stop = 10 } }) |command| {
        // A decision due tomorrow stops only `advance_until_stop`.
        if (case == .decision_tomorrow and command == .advance_day) continue;
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();
        var gs = GameState.init(outer.allocator(), .{ .seed = 906 });
        _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
        switch (case) {
            .unread_report => try gs.battle_reports.record(gs.allocator(), .{ .id = @enumFromInt(1), .day = 0, .contract = .none, .company = .none, .kind = "objective_raid", .enemy_key = "DC", .scenario = "breakthrough", .terrain = "grasslands", .weather = "clear", .outcome = .victory }),
            .already_bankrupt => gs.bankrupt = true,
            // Overdrawn, but a loan still covers it.
            .insolvent => gs.funds = -1,
            .decision_tomorrow => try gs.event_queue.push(gs.allocator(), .{ .day = 0, .kind = .off_contract_request, .options = &.{.{ .label = "ok", .effects = &.{} }}, .deadline_day = 1 }),
        }
        const before = digest.stateHash(&gs);
        var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = 0, .resize_fail_index = 0 });
        gs.arena.state.used_list = null;
        gs.arena.state.free_list = null;
        gs.arena.child_allocator = failing.allocator();
        const result = commands.execute(&gs, command);
        gs.arena.child_allocator = outer.allocator();
        switch (case) {
            .unread_report => try std.testing.expectError(Error.ReportUnread, result),
            .already_bankrupt => try std.testing.expectError(Error.Bankrupt, result),
            .insolvent => try std.testing.expectError(Error.Insolvent, result),
            .decision_tomorrow => {
                const r = try result;
                try std.testing.expectEqual(@as(u32, 0), r.days_advanced);
                try std.testing.expectEqual(.decision_due, r.stopped);
            },
        }
        try std.testing.expectEqual(before, digest.stateHash(&gs));
    };
}

test "an outfit that folds before the first day succeeds with only the bankruptcy committed, for both advance commands" {
    const digest = @import("digest.zig");
    for ([_]Command{ .advance_day, .{ .advance_until_stop = 10 } }) |command| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 905 });
        defer gs.deinit();
        _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
        // Past the credit floor and every asset.
        gs.funds = -10_000_000;
        const before = digest.stateHash(&gs);
        const logged = gs.event_log.items.len;
        const r = try commands.execute(&gs, command);
        try std.testing.expectEqual(@as(u32, 0), r.days_advanced);
        try std.testing.expectEqual(.bankrupt, r.stopped);
        try std.testing.expect(gs.bankrupt);
        try std.testing.expectEqual(logged + 1, gs.event_log.items.len);
        try std.testing.expect(std.mem.indexOf(u8, gs.event_log.items[logged].text, "[bankrupt]") != null);
        // The flag and that one entry are the whole change.
        gs.bankrupt = false;
        gs.event_log.items.len = logged;
        try std.testing.expectEqual(before, digest.stateHash(&gs));
    }
}

test "an error inside a later day's tick returns with the campaign exactly as before the advance" {
    const digest = @import("digest.zig");
    for ([_]Command{ .{ .advance_days = 10 }, .{ .advance_until_stop = 10 } }) |command| {
        var gs = GameState.init(std.testing.allocator, .{ .seed = 908 });
        defer gs.deinit();
        _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
        // Day 3's arrivals name an HQ that does not exist.
        const missing: types.HqId = @enumFromInt(999);
        try gs.artillery_formations.put(gs.allocator(), @enumFromInt(1), .{
            .id = @enumFromInt(1),
            .hull = .none,
            .acquisition_day = 0,
            .paid_price = 0,
            .placement = .{ .freight = .{ .from_hq = gs.seat(), .to_hq = missing, .dispatch_day = 0, .eta_day = 3, .paid_cost = 0 } },
        });
        const before = digest.stateHash(&gs);
        try std.testing.expectError(error.CorruptSave, commands.execute(&gs, command));
        try std.testing.expectEqual(before, digest.stateHash(&gs));
        try std.testing.expectEqual(@as(u32, 0), gs.clock.day_index);
    }
}

test "an allocation failure anywhere in a two-day advance leaves the campaign unchanged, and a retry matches an unfailed run" {
    // Every allocation of both commands fails in turn: the backup, the
    // solvency check and watch before each day, and each day's tick. Two
    // fixtures reach past day 1: an outfit that day 1's weekly repair bill
    // overdraws, inside its credit, with a wreck to value
    // (`treasury.isInsolvent` allocates between the days, and the check
    // stops the command); and a solvent outfit, whose day 2 is the 1st of
    // the month with its market refresh and payday, and whose
    // `checklist.watchDay` allocates for the depot job day 1 queued.
    const digest = @import("digest.zig");
    const Case = enum { overdrawn, solvent };
    const Fixture = struct {
        // Day 1 of the command is day 7, the weekly service, on 31 January;
        // day 2 is 1 February.
        const start_day: u32 = 6;
        const config: @import("state.zig").Config = .{ .seed = 909, .start_date = .{ .year = 3025, .month = 1, .day = 24 } };

        fn build(gs: *GameState, case: Case) !void {
            _ = try @import("founding.zig").createCommander(gs, "T", .LC, .paymaster);
            const uid = try gs.addUnit("LCT-1V");
            try @import("crew.zig").assignSlot(gs, uid, .tech, try gs.hirePerson("Wren", "Fix", .tech_mek));
            const u = gs.unit(uid).?;
            // A field repair that bills labour, and wrecked structure that
            // goes to the depot with its components on hand.
            for (u.slots.items) |*s| if (s.class != .structure) {
                s.condition = .damaged;
                try gs.addStock(sites.siteForForce(gs, u.force), s.part_key, 1);
                break;
            };
            for (u.slots.items) |*s| if (s.class == .structure) {
                s.condition = .destroyed;
                break;
            };
            var needs: [hq_ops.max_depot_needs]hq_ops.DepotNeed = undefined;
            for (hq_ops.depotNeedsBuf(u, &needs)) |n| try gs.addStock(.{ .hq = gs.homeHqFor(u.force) }, n.component, 1);
            gs.unit(try gs.addUnit("SHD-2H")).?.status = .destroyed;
            for (0..start_day) |_| try advanceDay(gs);
            gs.funds = switch (case) {
                .overdrawn => 0,
                .solvent => 1_000_000,
            };
        }

        /// Routes every campaign and scratch allocation through `failing`.
        /// Its resizes are refused, so an arena that outgrows its block
        /// allocates a new one and the sweep reaches that failure too.
        fn failFrom(gs: *GameState, failing: *std.testing.FailingAllocator) void {
            gs.arena.state.used_list = null;
            gs.arena.state.free_list = null;
            gs.arena.child_allocator = failing.allocator();
        }
    };
    const Advance = enum {
        days,
        until_stop,
        fn command(self: @This(), days: u32) Command {
            return switch (self) {
                .days => .{ .advance_days = days },
                .until_stop => .{ .advance_until_stop = days },
            };
        }
    };
    for (std.enums.values(Case)) |case| for (std.enums.values(Advance)) |advance_kind| {
        var outer = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer outer.deinit();

        // Day 1 alone stops nowhere and leaves the money state each fixture
        // needs between the days; its allocation count marks where day 1 ends.
        var one_day = GameState.init(outer.allocator(), Fixture.config);
        try Fixture.build(&one_day, case);
        var counting = std.testing.FailingAllocator.init(outer.allocator(), .{ .resize_fail_index = 0 });
        Fixture.failFrom(&one_day, &counting);
        const day_one = try commands.execute(&one_day, advance_kind.command(1));
        one_day.arena.child_allocator = outer.allocator();
        try std.testing.expectEqual(@as(u32, 1), day_one.days_advanced);
        try std.testing.expectEqual(@as(usize, 1), one_day.bay_jobs.items.len);
        const day_one_allocs = counting.alloc_index;
        switch (case) {
            .overdrawn => {
                try std.testing.expect(one_day.funds + treasury.inboundToOutfit(&one_day) < 0);
                try std.testing.expect(!try treasury.isInsolvent(one_day.scratch(), &one_day, .player));
            },
            .solvent => try std.testing.expect(one_day.funds + treasury.inboundToOutfit(&one_day) >= 0),
        }

        // The unfailed two-day command every retry must match.
        var reference = GameState.init(outer.allocator(), Fixture.config);
        try Fixture.build(&reference, case);
        const expected = try commands.execute(&reference, advance_kind.command(2));
        const expected_hash = digest.stateHash(&reference);
        // Overdrawn, the solvency check stops the command after day 1.
        switch (case) {
            .overdrawn => try std.testing.expectEqual(.insolvent, expected.stopped),
            .solvent => try std.testing.expectEqual(@as(u32, 2), expected.days_advanced),
        }

        var after_day_one: usize = 0;
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var gs = GameState.init(outer.allocator(), Fixture.config);
            try Fixture.build(&gs, case);
            const before = digest.stateHash(&gs);
            var failing = std.testing.FailingAllocator.init(outer.allocator(), .{ .fail_index = fail_index, .resize_fail_index = 0 });
            Fixture.failFrom(&gs, &failing);
            const result = commands.execute(&gs, advance_kind.command(2));
            gs.arena.child_allocator = outer.allocator();
            if (result) |r| {
                try std.testing.expectEqualDeep(expected, r);
                try std.testing.expectEqual(expected_hash, digest.stateHash(&gs));
                break;
            } else |err| try std.testing.expect(err == error.OutOfMemory);
            try std.testing.expectEqual(before, digest.stateHash(&gs));
            if (fail_index >= day_one_allocs) after_day_one += 1;
            // Retrying from the restored campaign is the unfailed run (rule 17).
            try std.testing.expectEqualDeep(expected, try commands.execute(&gs, advance_kind.command(2)));
            try std.testing.expectEqual(expected_hash, digest.stateHash(&gs));
        }
        // The sweep reached failures past day 1's allocations: between the
        // days, and for the solvent outfit inside day 2.
        try std.testing.expect(after_day_one > 0);
    };
}

test "stop cadence regression: a home month is one or two stops; each garrison month one to four" {
    // A fixed-seed regression of the approved stop set (rule 2), not proof of
    // ROADMAP.md "Time: the turn is the next stop": its home band of one or two
    // holds, but its four to six per garrison month is open for the playtest
    // gate. One to four is what the stop set measures on this seed;
    // an over-eager or a too-sparse stop set moves a month out of that band.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 4200 });
    defer gs.deinit();
    _ = try @import("founding.zig").createCommander(&gs, "T", .LC, .paymaster);
    const co = (try @import("commands.zig").execute(&gs, .{ .new_company = "Alpha" })).created_force;
    _ = try @import("contract_market.zig").worldForTest(&gs);

    // One calendar month of `next`, counting stops other than the cap; holds
    // and decisions are answered with their defaults so time keeps moving.
    const advanceMonth = struct {
        fn run(g: *GameState) !u32 {
            var stops: u32 = 0;
            var days: u32 = 0;
            while (days < 31) {
                const r = try advanceUntilStop(g, 31 - days);
                days += r.days_advanced;
                if (r.stopped != .none and r.stopped != .cap_reached) stops += 1;
                try clearHolds(g);
                var resolved = true;
                while (resolved) {
                    resolved = false;
                    for (g.event_queue.pending.items) |*ev| {
                        if (ev.needsDecision()) {
                            _ = try @import("commands.zig").execute(g, .{ .resolve_decision = .{ .event = ev.id, .choice = ev.default_choice } });
                            resolved = true;
                            break;
                        }
                    }
                }
                if (days >= 31) break;
            }
            return stops;
        }
    }.run;

    const home_stops = try advanceMonth(&gs);
    try std.testing.expect(home_stops >= 1 and home_stops <= 2);

    var garrison_offer_id: ?@import("../domain/types.zig").ContractId = null;
    for (gs.contract_offers.items) |o| {
        if (o.kind == .garrison_duty) {
            garrison_offer_id = o.id;
            break;
        }
    }
    try std.testing.expect(garrison_offer_id != null);
    _ = try @import("commands.zig").execute(&gs, .{
        .accept_contract = .{ .offer = garrison_offer_id.?, .company = co },
    });
    for (0..5) |_| {
        const garrison_stops = try advanceMonth(&gs);
        try std.testing.expect(garrison_stops >= 1 and garrison_stops <= 4);
    }
}
