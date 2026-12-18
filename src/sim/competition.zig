//! NPC competition for positions (P5d.1o; docs/p5d-conflict-world-design.md
//! §G "Competition for positions", decisions D5, O1-O9). When an offensive
//! conflict's side starts recruiting, a share of sides draws an NPC bid and
//! a fill day; on the fill day the best eligible merc company takes that
//! side's strike-day position as an ordinary contract through the NPC hire
//! (`contract_control.prepareHire`, `contract_control.commitHire`), and on
//! each player board one open offer of that side the bidder beats is marked
//! filled with its cause (`contract.fillCause`). Bids and fills read conflict
//! and merc company state only: no player presence, board, acceptance,
//! rating or standing is an input to any draw or hire (§K "Progression is
//! independent of the player"); those shape only which player offers are
//! marked and why. Draws on `.politics`.
//! No MekHQ counterpart: MekHQ has no persistent NPC companies taking
//! contracts (docs/mekhq-map.md).

const std = @import("std");
const types = @import("../domain/types.zig");
const tuning = @import("../domain/tuning.zig").t;
const conflict_mod = @import("../domain/conflict.zig");
const contract_mod = @import("../domain/contract.zig");
const faction_mod = @import("../domain/faction.zig");
const state_mod = @import("state.zig");
const GameState = state_mod.GameState;
const rng_mod = @import("rng.zig");
const contract_control = @import("contract_control.zig");
const contract_market = @import("contract_market.zig");
const merc_contracts = @import("merc_contracts.zig");
const rating = @import("rating.zig");

const PositionBid = conflict_mod.PositionBid;
const ConflictSide = contract_mod.ConflictSide;

/// The markets-phase competition step (§G; §K step 1, after the NPC contract
/// step `merc_contracts.runDaily` and before the board posts), in order:
/// 1. fills (`runFills`): each bid whose fill day is today, in the bids'
///    order, hires its bidder or lapses;
/// 2. rolls (`runRolls`): each hiring offensive side whose posting day is
///    today draws its bid.
/// Each fill and the day's rolls are failure-atomic; the advance command's
/// campaign backup keeps the day atomic (rule 17). Writes no log line, news
/// item or stop (decision O7).
pub fn runDaily(gs: *GameState) !void {
    try runFills(gs);
    try runRolls(gs);
}

// ---------------------------------------------------------------- rolls

/// One side's bid roll on its posting day `posting_day` (decision O2): one
/// draw on `rng`'s `.politics` below `bid_chance_bp`; on a hit a second, the
/// offset of `bid_fill_days_min` to `bid_fill_days_max` days, inclusive, and
/// the fill day `conflict.bidFillDay` of it against `strike_day`. Null on a
/// miss (one draw spent) and on a fill day not before the strike (both
/// spent).
pub fn rollBid(rng: *rng_mod.Rng, posting_day: u32, strike_day: u32) ?u32 {
    const pol = tuning.politics;
    if (rng.random(.politics).uintLessThan(u32, @intCast(types.full_bp)) >= pol.bid_chance_bp) return null;
    const offset = rng.random(.politics).intRangeAtMost(u32, pol.bid_fill_days_min, pol.bid_fill_days_max);
    return conflict_mod.bidFillDay(posting_day, offset, strike_day);
}

/// The rolls (decisions O1, O2, O6): for each unresolved offensive conflict
/// in `ConflictId` order, its aggressor then its defender side, when the
/// side's posting day (`conflict.postsFrom`) is today and its faction hires
/// (`merc_contracts.hiringFaction`), `rollBid` on a copy of `.politics`; a
/// fill day is kept as a pending bid. A standing need draws nothing. The
/// bids are prepared and their room reserved before the first change, then
/// inserted in (`ConflictId`, side) order with the staged stream, so an
/// error changes nothing (rule 12).
fn runRolls(gs: *GameState) !void {
    const today = gs.clock.day_index;
    var scratch = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch.deinit();
    var rolled: std.ArrayListUnmanaged(PositionBid) = .empty;
    var rng = gs.rng;
    for (gs.conflicts.values()) |*c| {
        if (c.outcome != null) continue;
        const o = conflict_mod.offense(c) orelse continue;
        for ([_]ConflictSide{ .aggressor, .defender }) |side| {
            const posting = conflict_mod.postsFrom(c, side) orelse continue;
            if (posting != today) continue;
            _ = try merc_contracts.hiringFaction(c, side) orelse continue;
            const fill_day = rollBid(&rng, posting, o.strike_day) orelse continue;
            try rolled.append(scratch.allocator(), .{ .conflict = c.id, .side = side, .fill_day = fill_day });
        }
    }
    try gs.position_bids.ensureUnusedCapacity(gs.allocator(), rolled.items.len);
    gs.position_bids.appendSliceAssumeCapacity(rolled.items);
    std.mem.sort(PositionBid, gs.position_bids.items, {}, bidLessThan);
    const stream = @intFromEnum(rng_mod.Stream.politics);
    gs.rng.prngs[stream] = rng.prngs[stream];
}

fn bidLessThan(_: void, a: PositionBid, b: PositionBid) bool {
    return conflict_mod.bidBefore(a, b);
}

// ---------------------------------------------------------------- fills

/// One merc company bidding for a side (decision O3), with its price and
/// the day it would arrive.
pub const Bidder = struct {
    /// Its pay base (`contract_market.npcPayBase` of its outfit).
    price: types.CBills,
    arrive_day: u32,
    id: types.MercCompanyId,
    force: types.ForceId,

    /// §G's tie order among bidders (decision O3): lower price, then earlier
    /// arrival, then lower `MercCompanyId`. Standing and rating are neutral
    /// for every merc company (R11b-D2), so they never separate two. The one
    /// bidder ranking. Pure.
    pub fn before(_: void, a: Bidder, b: Bidder) bool {
        if (a.price != b.price) return a.price < b.price;
        if (a.arrive_day != b.arrive_day) return a.arrive_day < b.arrive_day;
        return @intFromEnum(a.id) < @intFromEnum(b.id);
    }
};

/// Side `side` of conflict `c`'s bidders today (decision O3): the side's
/// hire candidates (`merc_contracts.rankCandidates`, hired by `employer`),
/// each priced and ranked by `Bidder.before`. Allocates the result from
/// `alloc`; draws nothing.
pub fn rankBidders(gs: *GameState, alloc: std.mem.Allocator, c: *const conflict_mod.Conflict, side: ConflictSide, employer: *const faction_mod.FactionRow) ![]Bidder {
    var candidates: std.ArrayListUnmanaged(merc_contracts.Candidate) = .empty;
    defer candidates.deinit(alloc);
    try merc_contracts.rankCandidates(gs, alloc, &candidates, c, side, employer);
    const bidders = try alloc.alloc(Bidder, candidates.items.len);
    for (candidates.items, bidders) |cand, *b| b.* = .{
        .price = contract_market.npcPayBase(gs, .{ .merc_company = cand.id }),
        .arrive_day = cand.arrive_day,
        .id = cand.id,
        .force = cand.force,
    };
    std.mem.sort(Bidder, bidders, {}, Bidder.before);
    return bidders;
}

/// One player offer a fill marks (decision O4): its index in
/// `gs.contract_offers` and its cause.
pub const Mark = struct {
    index: usize,
    cause: contract_mod.FillCause,
};

/// The player offers a fill on bid `bid` marks today (decisions O4, O8), one
/// per player board at most, in HQ order: on each player HQ's board, of the
/// offers of the bid's conflict and side that are unfilled and not retiring
/// today (`contract_market.offerRetires`), the lowest-`ContractId` one the
/// bidder, paid `bid_pay_month` and arriving `bid_arrive_day`, beats on a
/// cause (`contract.fillCause` against the offer's pay, the player's
/// arrival today plus `contract_market.offerTransitDays`, the player's
/// standing with its employer and `rating_pay_bp`). An offer the bidder
/// beats on nothing stays open. Location-sensitive per board (rule 22).
/// Allocates the result from `alloc`; draws nothing.
pub fn boardMarks(gs: *GameState, alloc: std.mem.Allocator, bid: PositionBid, bid_pay_month: types.CBills, bid_arrive_day: u32, rating_pay_bp: types.Bp) ![]Mark {
    const today = gs.clock.day_index;
    const month_start = gs.clock.date.day == 1;
    var marks: std.ArrayListUnmanaged(Mark) = .empty;
    errdefer marks.deinit(alloc);
    for (gs.hqs.values()) |*h| {
        if (!h.ownedByPlayer()) continue;
        var best: ?Mark = null;
        for (gs.contract_offers.items, 0..) |*o, oi| {
            if (o.offer_hq != h.id or o.conflict_id != bid.conflict or o.side != bid.side or o.filled != null) continue;
            if (contract_market.offerRetires(o, today, month_start)) continue;
            if (best) |b| if (@intFromEnum(gs.contract_offers.items[b.index].id) < @intFromEnum(o.id)) continue;
            const cause = contract_mod.fillCause(bid_pay_month, bid_arrive_day, .{
                .pay_month = o.terms.base_pay_month,
                .arrive_day = today +| contract_market.offerTransitDays(gs, o),
                .standing = gs.standing(o.employer_key),
                .rating_pay_bp = rating_pay_bp,
            }) orelse continue;
            best = .{ .index = oi, .cause = cause };
        }
        if (best) |b| try marks.append(alloc, b);
    }
    return marks.toOwnedSlice(alloc);
}

/// The fills (§G; decisions O3, O4, O5, O8): each bid whose fill day is
/// today, in the bids' order (`fillBid`). The player's rating, which the
/// marks read, is taken once before the first fill commits.
fn runFills(gs: *GameState) !void {
    const today = gs.clock.day_index;
    const due = for (gs.position_bids.items) |b| {
        if (b.fill_day == today) break true;
    } else false;
    if (!due) return;
    const rating_pay_bp = if (gs.contract_offers.items.len == 0) types.full_bp else rating.payBp(try rating.currentIndex(gs));
    var i: usize = 0;
    while (i < gs.position_bids.items.len) {
        if (gs.position_bids.items[i].fill_day != today) {
            i += 1;
            continue;
        }
        _ = try fillBid(gs, i, rating_pay_bp);
    }
}

/// Fill bid `index` of `gs.position_bids` today (decisions O3-O5): its
/// bidders (`rankBidders`) are tried in order through the NPC hire's
/// preparation (`contract_control.prepareHire`), an expected refusal
/// (`contract_control.HireRefusal`, `TooLateToArrive` above all) passing to
/// the next; the first admitted is the fill. Its marks (`boardMarks`) are
/// prepared, then the hire, the marks and the bid's removal are committed;
/// with no bidder admitted the bid lapses, removed with nothing else changed
/// and nothing drawn. Returns the fill contract's id, or null on a lapse.
/// A fill counts in `merc_contracts.sideHires` as every NPC contract does
/// and is not capped by it (decision O5). Allocation and corruption errors
/// propagate with nothing changed.
fn fillBid(gs: *GameState, index: usize, rating_pay_bp: types.Bp) !?types.ContractId {
    var scratch = std.heap.ArenaAllocator.init(gs.scratch());
    defer scratch.deinit();
    const sa = scratch.allocator();
    const bid = gs.position_bids.items[index];
    const c = gs.conflicts.getPtr(bid.conflict) orelse return error.CorruptSave;
    const employer = try merc_contracts.hiringFaction(c, bid.side) orelse return error.CorruptSave;
    const bidders = try rankBidders(gs, sa, c, bid.side, employer);
    const prepared = for (bidders) |b| {
        if (try tryPrepare(gs, bid, b.force)) |p| break p;
    } else {
        _ = gs.position_bids.orderedRemove(index);
        return null;
    };
    const n = &prepared.contract;
    const marks = try boardMarks(gs, sa, bid, n.terms.base_pay_month, n.arrive_day.?, rating_pay_bp);

    // ---- COMMIT: cannot fail ----
    const id = contract_control.commitHire(gs, &prepared);
    for (marks) |m| gs.contract_offers.items[m.index].filled = .{ .contract = id, .cause = m.cause };
    _ = gs.position_bids.orderedRemove(index);
    return id;
}

/// The NPC hire's preparation for company force `force` on `bid`'s side, or
/// null for an expected refusal, which changes nothing.
fn tryPrepare(gs: *GameState, bid: PositionBid, force: types.ForceId) error{ OutOfMemory, CorruptSave }!?contract_control.PreparedHire {
    return contract_control.prepareHire(gs, bid.conflict, bid.side, force) catch |err| switch (err) {
        error.OutOfMemory, error.CorruptSave => |e| return e,
        error.UnknownForce, error.NotACompany, error.CompanyDissolved, error.CompanyDeployed, error.CompanyInTransit, error.UnknownConflict, error.NoPosition, error.TooLateToArrive, error.OppositeSide => return null,
    };
}

// ---------------------------------------------------------------- load

/// Refuse a loaded campaign whose bids or filled offers no play reaches
/// (rules 1, 47, 48; docs/p5d-conflict-world-design.md §J; decisions O1-O4,
/// O8). Each pending bid names a loaded, unresolved offensive conflict whose
/// side's faction hires, whose posting day for that side is not after
/// today, with a fill day after today, before the strike and
/// `bid_fill_days_min` to `bid_fill_days_max` days after the posting day;
/// the bids are in strictly ascending (`ConflictId`, side) order, so one per
/// side. Each filled offer has a backer and a board, and its filler is a
/// loaded contract that is not the player's, backs the same conflict and
/// side, wants its company on the world the same day, and was taken
/// (`arrive_day − transit_days`) on or before today; at most one filled
/// offer per board, conflict and side; no contract carries a fill.
/// `CorruptSave` otherwise. Pure.
pub fn validate(gs: *const GameState) error{CorruptSave}!void {
    const pol = tuning.politics;
    const today = gs.clock.day_index;
    for (gs.position_bids.items, 0..) |b, i| {
        if (i > 0 and !conflict_mod.bidBefore(gs.position_bids.items[i - 1], b)) return error.CorruptSave;
        const c = gs.conflicts.getPtr(b.conflict) orelse return error.CorruptSave;
        if (c.outcome != null) return error.CorruptSave;
        const o = conflict_mod.offense(c) orelse return error.CorruptSave;
        _ = try merc_contracts.hiringFaction(c, b.side) orelse return error.CorruptSave;
        const posting = conflict_mod.postsFrom(c, b.side) orelse return error.CorruptSave;
        if (posting > today or b.fill_day <= today or b.fill_day >= o.strike_day) return error.CorruptSave;
        const offset = b.fill_day - posting;
        if (offset < pol.bid_fill_days_min or offset > pol.bid_fill_days_max) return error.CorruptSave;
    }
    for (gs.contracts.values()) |*c| if (c.filled != null) return error.CorruptSave;
    for (gs.contract_offers.items, 0..) |*o, oi| {
        const fill = o.filled orelse continue;
        if (o.conflict_id == .none or o.offer_hq == .none) return error.CorruptSave;
        const n = gs.contracts.getPtr(fill.contract) orelse return error.CorruptSave;
        if (gs.contractOwnedByPlayer(n)) return error.CorruptSave;
        if (n.conflict_id != o.conflict_id or n.side != o.side or n.on_station_by != o.on_station_by) return error.CorruptSave;
        const arrive = n.arrive_day orelse return error.CorruptSave;
        if (arrive -| n.transit_days > today) return error.CorruptSave;
        for (gs.contract_offers.items[0..oi]) |*p| {
            if (p.filled != null and p.offer_hq == o.offer_hq and p.conflict_id == o.conflict_id and p.side == o.side) return error.CorruptSave;
        }
    }
}

// ---------------------------------------------------------------- tests

const campaign_backup = @import("campaign_backup.zig");
const digest = @import("digest.zig");
const rivals = @import("rivals.zig");
const commands = @import("commands.zig");

/// Give each pending bid not yet in `placed` a bidder that can arrive, and
/// add it there: the first merc company its side may hire
/// (`merc_contracts.hireCandidate`) of the faction holding the bid's world
/// is based on that world, so its transit is nil and the campaign stays
/// one the loader accepts. Reads the political world and the merc companies
/// only, so twins sharing them place alike. With the shipped tuning most
/// bids lapse, every company too far to reach the strike. `placed` is in
/// `std.testing.allocator`. Tests only.
pub fn placeBiddersForTest(gs: *GameState, placed: *std.ArrayListUnmanaged(PositionBid)) !void {
    std.debug.assert(@import("builtin").is_test);
    bids: for (gs.position_bids.items) |bid| {
        for (placed.items) |p| if (std.meta.eql(p, bid)) continue :bids;
        try placed.append(std.testing.allocator, bid);
        const c = gs.conflicts.getPtr(bid.conflict).?;
        const world = @import("../domain/planet.zig").find(c.planet_key).?;
        const employer = (try merc_contracts.hiringFaction(c, bid.side)) orelse continue;
        const enemy = conflict_mod.sideFaction(c, bid.side.other()).?;
        for (gs.merc_companies.keys(), gs.merc_companies.values()) |id, company| {
            if (!std.mem.eql(u8, company.faction_key, world.faction)) continue;
            if (!merc_contracts.hireCandidate(gs, id, employer, enemy)) continue;
            (try rivals.mercCompanyBase(gs, id)).planet_key = c.planet_key;
            break;
        }
    }
}

/// A seed whose first `.politics` basis-point draw is below `bid_chance_bp`
/// when `hit`, else at or above it, and whose hit's fill falls before a
/// strike `strike_lead` days after the posting day when `in_time`, else not.
/// Tests only.
fn bidSeedForTest(hit: bool, in_time: bool, strike_lead: u32) u64 {
    var seed: u64 = 1;
    while (true) : (seed += 1) {
        var rng = rng_mod.Rng.init(seed);
        rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(seed, .politics);
        const roll = rng.random(.politics).uintLessThan(u32, @intCast(types.full_bp));
        if ((roll < tuning.politics.bid_chance_bp) != hit) continue;
        if (!hit) return seed;
        const offset = rng.random(.politics).intRangeAtMost(u32, tuning.politics.bid_fill_days_min, tuning.politics.bid_fill_days_max);
        if ((offset < strike_lead) == in_time) return seed;
    }
}

/// A founded campaign (`merc_contracts.conflictForTest`: an LC commander,
/// an offensive conflict opened today, its strike a year out) whose
/// conflict is discovered the day before its strike, so its defender posts
/// on no day a test reaches, and whose aggressor's offers on the seat board
/// are posted for that strike; no bid pending. Returns the conflict. Tests
/// only.
fn rollDayForTest(gs: *GameState) !types.ConflictId {
    const id = try merc_contracts.conflictForTest(gs);
    const c = gs.conflicts.getPtr(id).?;
    c.discovery_day = c.strike_day.? - 1;
    var i: usize = 0;
    while (i < gs.contract_offers.items.len) {
        if (gs.contract_offers.items[i].conflict_id == id) _ = gs.contract_offers.orderedRemove(i) else i += 1;
    }
    try contract_market.refresh(gs);
    try std.testing.expectEqual(gs.clock.day_index, c.opened_day);
    try std.testing.expect(for (gs.contract_offers.items) |o| {
        if (o.conflict_id == id) break o.on_station_by == c.strike_day;
    } else false);
    try std.testing.expectEqual(@as(usize, 0), gs.position_bids.items.len);
    return id;
}

test "a hiring offensive side draws its bid once on .politics on its posting day, a hit drawing a fill day before the strike and a miss none; a late fill day records nothing with both draws spent, and a standing need or a non-hiring faction draws nothing" {
    // Decisions O1, O2, O6. The founded campaign also opened its standing
    // needs today; only the offensive conflict's aggressor posts today.
    const strike_lead = 365;
    var gs = GameState.init(std.testing.allocator, .{ .seed = 96001 });
    defer gs.deinit();
    const id = try rollDayForTest(&gs);
    var standing: usize = 0;
    for (gs.conflicts.values()) |c| standing += @intFromBool(c.family == .standing and c.opened_day == gs.clock.day_index);
    try std.testing.expect(standing > 0);
    const Case = struct { name: []const u8, hit: bool, in_time: bool, lead: u32, draws: usize, bid: bool };
    const cases = [_]Case{
        .{ .name = "hit", .hit = true, .in_time = true, .lead = strike_lead, .draws = 2, .bid = true },
        .{ .name = "miss", .hit = false, .in_time = true, .lead = strike_lead, .draws = 1, .bid = false },
        .{ .name = "late", .hit = true, .in_time = false, .lead = tuning.politics.bid_fill_days_max, .draws = 2, .bid = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        merc_contracts.strikeInForTest(&g, id, case.lead);
        const seed = bidSeedForTest(case.hit, case.in_time, case.lead);
        g.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(seed, .politics);
        var expected = g.rng;
        const first = expected.random(.politics).uintLessThan(u32, @intCast(types.full_bp));
        try std.testing.expectEqual(case.hit, first < tuning.politics.bid_chance_bp);
        var offset: u32 = 0;
        if (case.draws == 2) offset = expected.random(.politics).intRangeAtMost(u32, tuning.politics.bid_fill_days_min, tuning.politics.bid_fill_days_max);
        try runDaily(&g);
        try std.testing.expectEqualSlices(u8, &expected.encode(.politics), &g.rng.encode(.politics));
        if (!case.bid) {
            try std.testing.expectEqual(@as(usize, 0), g.position_bids.items.len);
            continue;
        }
        try std.testing.expectEqual(@as(usize, 1), g.position_bids.items.len);
        const b = g.position_bids.items[0];
        try std.testing.expectEqual(id, b.conflict);
        try std.testing.expectEqual(ConflictSide.aggressor, b.side);
        try std.testing.expectEqual(g.clock.day_index + offset, b.fill_day);
        try validate(&g);
    }
    // A faction that hires no one draws nothing; neither does a day that is
    // no side's posting day.
    for ([_][]const u8{ "faction", "day" }) |what| {
        errdefer std.debug.print("{s}\n", .{what});
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        g.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(bidSeedForTest(true, true, strike_lead), .politics);
        if (std.mem.eql(u8, what, "faction")) g.conflicts.getPtr(id).?.aggressor.?.faction_key = "CS" else g.clock.advance();
        const before = digest.stateHash(&g);
        try runDaily(&g);
        try std.testing.expectEqual(before, digest.stateHash(&g));
    }
}

test "a bid's fill offset is drawn from the inclusive day range, both bounds reached" {
    // Decision O2.
    const pol = tuning.politics;
    var low = false;
    var high = false;
    var seed: u64 = 1;
    while (seed < 4_000 and !(low and high)) : (seed += 1) {
        var rng = rng_mod.Rng.init(seed);
        const day = rollBid(&rng, 100, 100 + pol.bid_fill_days_max + 1) orelse continue;
        const offset = day - 100;
        try std.testing.expect(offset >= pol.bid_fill_days_min and offset <= pol.bid_fill_days_max);
        low = low or offset == pol.bid_fill_days_min;
        high = high or offset == pol.bid_fill_days_max;
    }
    try std.testing.expect(low and high);
}

test "bidders rank by price, then arrival, then company id" {
    // Decision O3: §G's tie order.
    const b = struct {
        fn of(price: types.CBills, arrive: u32, id: u32) Bidder {
            return .{ .price = price, .arrive_day = arrive, .id = @enumFromInt(id), .force = @enumFromInt(id) };
        }
    }.of;
    // Cheaper first, whatever its arrival or id.
    try std.testing.expect(Bidder.before({}, b(100, 90, 9), b(101, 10, 1)));
    // Tying on price: the earlier arrival.
    try std.testing.expect(Bidder.before({}, b(100, 10, 9), b(100, 11, 1)));
    // Tying on both: the lower id.
    try std.testing.expect(Bidder.before({}, b(100, 10, 1), b(100, 10, 2)));
    try std.testing.expect(!Bidder.before({}, b(100, 10, 2), b(100, 10, 1)));
    // The campaign's bidders are the side's hire candidates in that order.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 96002 });
    defer gs.deinit();
    const id = try rollDayForTest(&gs);
    const c = gs.conflicts.getPtr(id).?;
    const employer = (try merc_contracts.hiringFaction(c, .aggressor)).?;
    const bidders = try rankBidders(&gs, std.testing.allocator, c, .aggressor, employer);
    defer std.testing.allocator.free(bidders);
    try std.testing.expect(bidders.len > 1);
    var candidates: std.ArrayListUnmanaged(merc_contracts.Candidate) = .empty;
    defer candidates.deinit(std.testing.allocator);
    try merc_contracts.rankCandidates(&gs, std.testing.allocator, &candidates, c, .aggressor, employer);
    try std.testing.expectEqual(candidates.items.len, bidders.len);
    for (bidders, 0..) |x, i| {
        try std.testing.expectEqual(contract_market.npcPayBase(&gs, .{ .merc_company = x.id }), x.price);
        if (i > 0) try std.testing.expect(Bidder.before({}, bidders[i - 1], x));
    }
}

/// A campaign whose bid on conflict `id`'s aggressor side fills today: the
/// day after `rollDayForTest`'s opening (no side posts today), the bid due
/// today. Tests only.
fn fillDayForTest(gs: *GameState) !types.ConflictId {
    const id = try rollDayForTest(gs);
    gs.clock.advance();
    try gs.position_bids.append(gs.allocator(), .{ .conflict = id, .side = .aggressor, .fill_day = gs.clock.day_index });
    return id;
}

test "on its fill day a bid hires its first bidder as the NPC hire would, a contract for the strike counted among the side's hires, and the bid leaves" {
    // Decisions O3, O5: a fill is an R11 contract.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 96003 });
    defer gs.deinit();
    const id = try fillDayForTest(&gs);
    const c = gs.conflicts.get(id).?;
    const bidders = try rankBidders(&gs, std.testing.allocator, &c, .aggressor, (try merc_contracts.hiringFaction(&c, .aggressor)).?);
    defer std.testing.allocator.free(bidders);
    // The NPC hire of the first bidder on a copy: the fill must equal it.
    var twin = try campaign_backup.take(&gs);
    defer campaign_backup.discard(&twin);
    _ = twin.position_bids.pop();
    const want = try contract_control.hireMercCompany(&twin, id, .aggressor, bidders[0].force);
    try std.testing.expectEqual(@as(usize, 0), merc_contracts.sideHires(&gs, id, .aggressor));
    try runDaily(&gs);
    try std.testing.expectEqual(@as(usize, 0), gs.position_bids.items.len);
    try std.testing.expectEqual(@as(usize, 1), merc_contracts.sideHires(&gs, id, .aggressor));
    const hired = gs.contracts.get(want).?;
    try std.testing.expectEqual(contract_mod.ContractStatus.transit, hired.status);
    try std.testing.expectEqual(bidders[0].force, hired.assigned_company);
    try std.testing.expectEqual(c.strike_day, hired.on_station_by);
    try std.testing.expectEqual(@as(?conflict_mod.HireKind, .recruitment), conflict_mod.hireKind(&c, .aggressor, hired.on_station_by));
    // Contracts, funds, the company's world and `.politics` as the hire's.
    for (gs.contract_offers.items) |*o| o.filled = null;
    try std.testing.expectEqual(digest.stateHash(&twin), digest.stateHash(&gs));
}

test "a bidder too late to arrive is passed over for the next that can, and with none the bid lapses changing nothing else and drawing nothing" {
    // Decision O3: a refusal passes to the next bidder.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 96004 });
    defer gs.deinit();
    const id = try fillDayForTest(&gs);
    const c = gs.conflicts.get(id).?;
    const bidders = try rankBidders(&gs, std.testing.allocator, &c, .aggressor, (try merc_contracts.hiringFaction(&c, .aggressor)).?);
    defer std.testing.allocator.free(bidders);
    const grace = tuning.market.position_close_grace_days;
    const today = gs.clock.day_index;
    // A strike the first bidder cannot reach in time but a nearer one can.
    const near = for (bidders[1..]) |b| {
        if (b.arrive_day < bidders[0].arrive_day) break b;
    } else return error.TestNoNearerBidder;
    var late = try campaign_backup.take(&gs);
    defer campaign_backup.discard(&late);
    merc_contracts.strikeInForTest(&late, id, near.arrive_day - today + grace);
    const expected = for (bidders) |b| {
        if (b.arrive_day <= near.arrive_day) break b;
    } else unreachable;
    try std.testing.expect(expected.id != bidders[0].id);
    try runDaily(&late);
    var hires: usize = 0;
    for (late.contracts.values()) |*k| if (k.conflict_id == id and !late.contractOwnedByPlayer(k)) {
        hires += 1;
        try std.testing.expectEqual(expected.force, k.assigned_company);
    };
    try std.testing.expectEqual(@as(usize, 1), hires);
    // Every bidder too late: the bid lapses.
    var none = try campaign_backup.take(&gs);
    defer campaign_backup.discard(&none);
    merc_contracts.strikeInForTest(&none, id, 2);
    var lapsed = try campaign_backup.take(&none);
    defer campaign_backup.discard(&lapsed);
    _ = lapsed.position_bids.pop();
    try runDaily(&none);
    try std.testing.expectEqual(digest.stateHash(&lapsed), digest.stateHash(&none));
}

/// The contract the bid on conflict `id` fills today, hired on a copy of
/// `gs`. Tests only.
fn fillTermsForTest(gs: *GameState, id: types.ConflictId) !contract_mod.Contract {
    var probe = try campaign_backup.take(gs);
    defer campaign_backup.discard(&probe);
    try runFills(&probe);
    for (probe.contracts.values()) |k| if (k.conflict_id == id and !probe.contractOwnedByPlayer(&k)) return k;
    return error.TestNoFill;
}

test "a fill marks on each player board the lowest-id open offer of its side it beats, with its cause, and leaves an offer it beats on nothing open, so a board whose offer pays more is filled and another's paying less is not" {
    // Decisions O4, O7; rules 22, 23, 71: two boards, one beaten on price.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 96005 });
    defer gs.deinit();
    const id = try fillDayForTest(&gs);
    const seat = gs.seat();
    const n = try fillTermsForTest(&gs, id);
    // A second player board, at the edge of the seat's ring, posting the
    // same side's position at its own pay, as a beachhead board would.
    const planet_mod = @import("../domain/planet.zig");
    const home_world = planet_mod.find(gs.hqs.getPtr(seat).?.planet_key).?;
    var far_key: []const u8 = "";
    var far_dist: u32 = 0;
    for (planet_mod.catalog) |*p| {
        const d = planet_mod.distanceLy(p, home_world);
        if (d <= gs.hqs.getPtr(seat).?.influenceLy() and d > far_dist) {
            far_dist = d;
            far_key = p.key;
        }
    }
    const second = (try commands.execute(&gs, .{ .found_hq = .{ .name = "Far", .planet_key = far_key } })).created_hq;
    var side_offers: usize = 0;
    for (gs.contract_offers.items) |o| side_offers += @intFromBool(o.conflict_id == id and o.side == .aggressor and o.offer_hq == seat);
    try std.testing.expect(side_offers > 0);
    const seat_offer = for (gs.contract_offers.items) |o| {
        if (o.conflict_id == id and o.side == .aggressor and o.offer_hq == seat) break o;
    } else unreachable;
    var copy = seat_offer;
    copy.id = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    copy.offer_hq = second;
    try gs.contract_offers.append(gs.allocator(), copy);
    // Every seat offer of the side pays more than the bidder; the second
    // board's pays less. The bidder arrives long after the player's ETA, and
    // the player's standing is 0 and rating C, so price is the only cause.
    for (gs.contract_offers.items) |*o| if (o.conflict_id == id and o.side == .aggressor) {
        o.terms.base_pay_month = if (o.offer_hq == seat) n.terms.base_pay_month + 1 else n.terms.base_pay_month - 1;
    };
    try gs.faction_standing.put(gs.allocator(), seat_offer.employer_key, 0);
    const bid = gs.position_bids.items[0];
    const marks = try boardMarks(&gs, std.testing.allocator, bid, n.terms.base_pay_month, gs.clock.day_index + 1_000, rating.payBp(2));
    defer std.testing.allocator.free(marks);
    try std.testing.expectEqual(@as(usize, 1), marks.len);
    const marked = gs.contract_offers.items[marks[0].index];
    try std.testing.expectEqual(seat, marked.offer_hq);
    try std.testing.expectEqual(contract_mod.FillCause.price, marks[0].cause);
    // The lowest-id offer of the side on the seat board.
    for (gs.contract_offers.items) |o| if (o.conflict_id == id and o.side == .aggressor and o.offer_hq == seat) {
        try std.testing.expect(@intFromEnum(marked.id) <= @intFromEnum(o.id));
    };
    // With the bidder dearer than every offer, no board is marked.
    const none = try boardMarks(&gs, std.testing.allocator, bid, n.terms.base_pay_month + 2, gs.clock.day_index + 1_000, rating.payBp(2));
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "close-day priority: an offer accepted before the fill day is held and the bid still hires; on the fill day only another offer of the side is marked, with the filler and its cause, and an offer past its close day is not and retires" {
    // §G "close-day priority"; decisions O1, O4.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 96006 });
    defer gs.deinit();
    const id = try rollDayForTest(&gs);
    const seat = gs.seat();
    const alpha = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    var side: std.ArrayListUnmanaged(types.ContractId) = .empty;
    defer side.deinit(std.testing.allocator);
    for (gs.contract_offers.items) |o| if (o.conflict_id == id and o.side == .aggressor and o.offer_hq == seat) try side.append(std.testing.allocator, o.id);
    try std.testing.expect(side.items.len >= 2);
    // Three offers of the side: the first is accepted, the second marked, a
    // third closes before the fill day.
    const third = for (gs.contract_offers.items) |o| {
        if (o.id == side.items[1]) break o;
    } else unreachable;
    var closing = third;
    closing.id = @enumFromInt(gs.next_contract_id);
    gs.next_contract_id += 1;
    closing.close_day = gs.clock.day_index + 1;
    try gs.contract_offers.append(gs.allocator(), closing);
    try gs.position_bids.append(gs.allocator(), .{ .conflict = id, .side = .aggressor, .fill_day = gs.clock.day_index + 3 });
    for (0..2) |_| {
        gs.clock.advance();
        try runDaily(&gs);
    }
    // The day before the fill day: the first offer is taken and held.
    _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = side.items[0], .company = alpha } });
    gs.clock.advance();
    // Every remaining offer of the side pays more than any bidder, so each
    // is beaten on price.
    for (gs.contract_offers.items) |*o| if (o.conflict_id == id and o.side == .aggressor) {
        o.terms.base_pay_month = std.math.maxInt(i32);
    };
    try runDaily(&gs);
    try std.testing.expectEqual(@as(usize, 0), gs.position_bids.items.len);
    try std.testing.expectEqual(@as(usize, 1), merc_contracts.sideHires(&gs, id, .aggressor));
    try std.testing.expect(gs.contracts.get(side.items[0]).?.holdsPosition());
    var filler: ?types.ContractId = null;
    for (gs.contracts.values()) |*k| if (k.conflict_id == id and !gs.contractOwnedByPlayer(k)) {
        filler = k.id;
    };
    for (gs.contract_offers.items) |o| {
        if (o.id == side.items[1]) {
            try std.testing.expectEqual(contract_mod.Fill{ .contract = filler.?, .cause = .price }, o.filled.?);
        } else try std.testing.expectEqual(@as(?contract_mod.Fill, null), o.filled);
    }
    // The board retires the closed offer unfilled.
    try contract_market.refresh(&gs);
    for (gs.contract_offers.items) |o| try std.testing.expect(o.id != closing.id);
}

test "accepting or negotiating a filled offer is refused PositionFilled with the full campaign unchanged, its other offers still taken" {
    // §G "refusal consumes nothing"; decision O8; rules 10, 13.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 96009 });
    defer gs.deinit();
    const id = try fillDayForTest(&gs);
    const alpha = (try commands.execute(&gs, .{ .new_company = "Alpha" })).created_force;
    for (gs.contract_offers.items) |*o| if (o.conflict_id == id) {
        o.terms.base_pay_month = std.math.maxInt(i32);
    };
    try runDaily(&gs);
    const filled = for (gs.contract_offers.items) |o| {
        if (o.filled != null) break o.id;
    } else return error.TestNoFill;
    const before = digest.stateHash(&gs);
    try std.testing.expectError(commands.Error.PositionFilled, commands.execute(&gs, .{ .accept_contract = .{ .offer = filled, .company = alpha } }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    try std.testing.expectError(commands.Error.PositionFilled, commands.execute(&gs, .{ .negotiate = .{ .offer = filled, .term = .pay } }));
    try std.testing.expectEqual(before, digest.stateHash(&gs));
    // An unfilled offer of another side or conflict is taken as before.
    const open = for (gs.contract_offers.items) |o| {
        if (o.filled == null and o.offer_hq == gs.seat() and o.conflict_id != id) break o.id;
    } else return error.TestNoOpenOffer;
    _ = try commands.execute(&gs, .{ .accept_contract = .{ .offer = open, .company = alpha } });
}

test "a fill day and a roll day each change nothing when any allocation fails, and the retry is the unfailed day" {
    // Rules 12, 14, 17, 69: (a) the hire, the marks and the bid's removal;
    // (b) the staged draws and the bid's insertion.
    for ([_][]const u8{ "fill", "roll" }) |what| {
        errdefer std.debug.print("{s}\n", .{what});
        var gs = GameState.init(std.testing.allocator, .{ .seed = 96007 });
        defer gs.deinit();
        if (std.mem.eql(u8, what, "fill")) {
            const id = try fillDayForTest(&gs);
            for (gs.contract_offers.items) |*o| if (o.conflict_id == id) {
                o.terms.base_pay_month = std.math.maxInt(i32);
            };
        } else {
            _ = try rollDayForTest(&gs);
            gs.rng.prngs[@intFromEnum(rng_mod.Stream.politics)] = rng_mod.Rng.fresh(bidSeedForTest(true, true, 365), .politics);
        }
        var reference = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&reference);
        try runDaily(&reference);
        if (std.mem.eql(u8, what, "fill")) {
            var marked = false;
            for (reference.contract_offers.items) |o| marked = marked or o.filled != null;
            try std.testing.expect(marked);
        } else try std.testing.expectEqual(@as(usize, 1), reference.position_bids.items.len);
        const before = digest.stateHash(&gs);
        var failures: usize = 0;
        var i: usize = 0;
        while (true) : (i += 1) {
            var copy = try campaign_backup.take(&gs);
            defer campaign_backup.discard(&copy);
            var failing = std.testing.FailingAllocator.init(copy.arena.child_allocator, .{ .fail_index = i });
            const backing = copy.arena.child_allocator;
            copy.arena.child_allocator = failing.allocator();
            defer copy.arena.child_allocator = backing;
            if (runDaily(&copy)) |_| {
                try std.testing.expectEqual(digest.stateHash(&reference), digest.stateHash(&copy));
                break;
            } else |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                try std.testing.expectEqual(before, digest.stateHash(&copy));
                failures += 1;
            }
        }
        try std.testing.expect(failures > 0);
    }
}

/// What a fixed-seed run of the markets phase did (decision O2's balance
/// for the playtest gate): the sides that rolled, how each roll fell, the
/// fills and lapses, the player offers filled by cause, and the merc
/// companies on contract on each 1st.
const CompetitionReportForTest = struct {
    sides_rolled: usize = 0,
    misses: usize = 0,
    bids: usize = 0,
    late_rolls: usize = 0,
    fills: usize = 0,
    lapses: usize = 0,
    filled: [4]usize = .{ 0, 0, 0, 0 },
    committed: [24]usize = @splat(0),
};

/// Run a founded campaign's markets phase (`politics.advanceWorld`,
/// `merc_contracts.runDaily`, this step when `bids`, the board) day by day
/// for 24 months from seed `seed`, and report it. Tests only.
fn reportRunForTest(seed: u64, bids: bool) !CompetitionReportForTest {
    const politics = @import("politics.zig");
    var gs = GameState.init(std.testing.allocator, .{ .seed = seed });
    defer gs.deinit();
    _ = try commands.execute(&gs, .{ .create_commander = .{ .name = "T", .origin = .LC, .profession = .line_officer } });
    var r: CompetitionReportForTest = .{};
    var month: usize = 0;
    while (month < 24) {
        gs.clock.advance();
        const today = gs.clock.day_index;
        try politics.advanceWorld(&gs);
        try merc_contracts.runDaily(&gs);
        if (bids) {
            // The day's rolls, replayed on a copy of the stream.
            var rng = gs.rng;
            for (gs.conflicts.values()) |*c| {
                if (c.outcome != null) continue;
                const o = conflict_mod.offense(c) orelse continue;
                for ([_]ConflictSide{ .aggressor, .defender }) |side| {
                    if (conflict_mod.postsFrom(c, side).? != today) continue;
                    _ = try merc_contracts.hiringFaction(c, side) orelse continue;
                    r.sides_rolled += 1;
                    if (rng.random(.politics).uintLessThan(u32, @intCast(types.full_bp)) >= tuning.politics.bid_chance_bp) {
                        r.misses += 1;
                        continue;
                    }
                    const offset = rng.random(.politics).intRangeAtMost(u32, tuning.politics.bid_fill_days_min, tuning.politics.bid_fill_days_max);
                    if (conflict_mod.bidFillDay(today, offset, o.strike_day) == null) r.late_rolls += 1 else r.bids += 1;
                }
            }
            var due: usize = 0;
            for (gs.position_bids.items) |b| due += @intFromBool(b.fill_day == today);
            var unfilled: std.ArrayListUnmanaged(types.ContractId) = .empty;
            defer unfilled.deinit(std.testing.allocator);
            for (gs.contract_offers.items) |o| if (o.filled == null) try unfilled.append(std.testing.allocator, o.id);
            const contracts = gs.contracts.count();
            try runDaily(&gs);
            const hired = gs.contracts.count() - contracts;
            r.fills += hired;
            r.lapses += due - hired;
            for (gs.contract_offers.items) |o| if (o.filled) |f| if (std.mem.indexOfScalar(types.ContractId, unfilled.items, o.id) != null) {
                r.filled[@intFromEnum(f.cause)] += 1;
            };
        }
        try contract_market.refresh(&gs);
        if (gs.clock.date.day == 1) {
            for (gs.contracts.values()) |*c| r.committed[month] += @intFromBool(!gs.contractOwnedByPlayer(c) and c.isRunning());
            month += 1;
        }
    }
    try validate(&gs);
    return r;
}

test "a fixed-seed 24-month run's bids are pinned: the sides rolled, misses, bids and late rolls, the fills and lapses, the player offers filled by cause, and the merc companies on contract each 1st beside the run without bids" {
    // Rule 67: pinned outcomes of one seed, which also report the balance of
    // decisions O2-O5 for the playtest gate.
    const with = try reportRunForTest(96010, true);
    const without = try reportRunForTest(96010, false);
    errdefer std.debug.print("competition report: {any}\nwithout bids: {any}\n", .{ with, without.committed });
    try std.testing.expectEqual(with.sides_rolled, with.misses + with.bids + with.late_rolls);
    try std.testing.expectEqual(@as(usize, 0), without.sides_rolled + without.fills + without.lapses);
    const want: CompetitionReportForTest = .{
        .sides_rolled = 92,
        .misses = 53,
        .bids = 34,
        .late_rolls = 5,
        .fills = 0,
        .lapses = 33,
        .filled = .{ 0, 0, 0, 0 },
        .committed = .{ 1, 2, 3, 3, 3, 3, 3, 5, 5, 5, 5, 6, 4, 5, 5, 4, 5, 4, 2, 3, 3, 3, 3, 3 },
    };
    try std.testing.expectEqual(want, with);
    const want_without: [24]usize = .{ 1, 1, 2, 3, 4, 4, 3, 4, 4, 4, 5, 5, 5, 5, 4, 4, 5, 6, 6, 5, 5, 5, 6, 4 };
    try std.testing.expectEqual(want_without, without.committed);
}

test "two campaigns differing only in the player having taken one of a pending bid's side offers before its fill day hire the same filler on the same terms" {
    // §K "Progression is independent of the player"; decision O1: the
    // player's acceptance is no input to a fill.
    var a = GameState.init(std.testing.allocator, .{ .seed = 96011 });
    defer a.deinit();
    var b = GameState.init(std.testing.allocator, .{ .seed = 96011 });
    defer b.deinit();
    var ids: [2]types.ConflictId = undefined;
    for ([_]*GameState{ &a, &b }, &ids) |g, *id| {
        id.* = try rollDayForTest(g);
        try g.position_bids.append(g.allocator(), .{ .conflict = id.*, .side = .aggressor, .fill_day = g.clock.day_index + 2 });
        g.clock.advance();
        try runDaily(g);
    }
    const alpha = (try commands.execute(&b, .{ .new_company = "Alpha" })).created_force;
    const taken = for (b.contract_offers.items) |o| {
        if (o.conflict_id == ids[1] and o.side == .aggressor) break o.id;
    } else return error.TestNoOffer;
    _ = try commands.execute(&b, .{ .accept_contract = .{ .offer = taken, .company = alpha } });
    for ([_]*GameState{ &a, &b }) |g| {
        g.clock.advance();
        try runDaily(g);
    }
    var fillers: [2]?contract_mod.Contract = .{ null, null };
    for ([_]*GameState{ &a, &b }, &fillers) |g, *f| {
        for (g.contracts.values()) |*k| if (!g.contractOwnedByPlayer(k)) {
            if (f.* != null) return error.TestTwoFillers;
            f.* = k.*;
        };
    }
    const x = fillers[0].?;
    const y = fillers[1].?;
    try std.testing.expectEqual(x.assigned_company, y.assigned_company);
    try std.testing.expectEqual(x.arrive_day, y.arrive_day);
    try std.testing.expectEqual(x.kind, y.kind);
    try std.testing.expectEqualDeep(x.terms, y.terms);
    try std.testing.expectEqualSlices(u8, &a.rng.encode(.politics), &b.rng.encode(.politics));
    try std.testing.expectEqual(@as(usize, 0), b.position_bids.items.len);
}

test "the loader refuses a bid or a filled offer no play reaches" {
    // Rules 1, 47, 48, 70; decisions O1-O4, O8.
    var gs = GameState.init(std.testing.allocator, .{ .seed = 96008 });
    defer gs.deinit();
    const id = try fillDayForTest(&gs);
    // A day's fill first, so a filled offer exists, then a pending bid on
    // the same conflict's defender side, as discovery would roll it.
    for (gs.contract_offers.items) |*o| if (o.conflict_id == id) {
        o.terms.base_pay_month = std.math.maxInt(i32);
    };
    try runFills(&gs);
    const k = gs.conflicts.getPtr(id).?;
    k.discovery_day = gs.clock.day_index;
    try gs.position_bids.append(gs.allocator(), .{ .conflict = id, .side = .defender, .fill_day = gs.clock.day_index + tuning.politics.bid_fill_days_min });
    try validate(&gs);
    const filled_index = for (gs.contract_offers.items, 0..) |o, i| {
        if (o.filled != null) break i;
    } else return error.TestNoFill;
    const filler = gs.contract_offers.items[filled_index].filled.?.contract;
    const Case = enum {
        unknown_conflict,
        resolved_conflict,
        standing_conflict,
        non_hiring_faction,
        posting_after_today,
        fill_day_today,
        fill_day_at_strike,
        offset_below_min,
        offset_above_max,
        out_of_order,
        duplicate_side,
        fill_without_backer,
        fill_without_board,
        unknown_filler,
        player_filler,
        filler_other_side,
        filler_other_station_day,
        filler_taken_after_today,
        second_fill_on_board,
        contract_with_fill,
    };
    for (std.enums.values(Case)) |case| {
        errdefer std.debug.print("case {s}\n", .{@tagName(case)});
        var g = try campaign_backup.take(&gs);
        defer campaign_backup.discard(&g);
        const b = &g.position_bids.items[0];
        const c = g.conflicts.getPtr(id).?;
        const offer = &g.contract_offers.items[filled_index];
        const n = g.contracts.getPtr(filler).?;
        switch (case) {
            .unknown_conflict => b.conflict = @enumFromInt(g.next_conflict_id),
            .resolved_conflict => c.outcome = .defender_held,
            .standing_conflict => c.family = .standing,
            .non_hiring_faction => c.defender.faction_key = "CS",
            .posting_after_today => c.discovery_day = g.clock.day_index + 1,
            .fill_day_today => b.fill_day = g.clock.day_index,
            .fill_day_at_strike => b.fill_day = c.strike_day.?,
            .offset_below_min => b.fill_day = g.clock.day_index + tuning.politics.bid_fill_days_min - 1,
            .offset_above_max => b.fill_day = g.clock.day_index + tuning.politics.bid_fill_days_max + 1,
            .out_of_order => try g.position_bids.append(g.allocator(), .{ .conflict = id, .side = .aggressor, .fill_day = b.fill_day }),
            .duplicate_side => try g.position_bids.append(g.allocator(), b.*),
            .fill_without_backer => offer.conflict_id = .none,
            .fill_without_board => offer.offer_hq = .none,
            .unknown_filler => offer.filled.?.contract = @enumFromInt(g.next_contract_id),
            .player_filler => n.assigned_company = (try commands.execute(&g, .{ .new_company = "Alpha" })).created_force,
            .filler_other_side => n.side = .defender,
            .filler_other_station_day => n.on_station_by = n.on_station_by.? - 1,
            .filler_taken_after_today => n.arrive_day = g.clock.day_index + n.transit_days + 1,
            .second_fill_on_board => {
                var twin = offer.*;
                twin.id = @enumFromInt(g.next_contract_id);
                g.next_contract_id += 1;
                try g.contract_offers.append(g.allocator(), twin);
            },
            .contract_with_fill => n.filled = offer.filled,
        }
        try std.testing.expectError(error.CorruptSave, validate(&g));
    }
}
