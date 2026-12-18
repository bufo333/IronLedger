//! GameState: the one big tree the simulation systems operate on (ARCH §4).
//! Owned by an arena; pure and deterministic — no I/O, no wall clock.
//! MekHQ counterpart: `Campaign`, decomposed: state lives here, behavior
//! lives in the system modules (tick.zig, commands.zig, ...) (docs/mekhq-map.md).

const std = @import("std");
const tuning = @import("../domain/tuning.zig").t;
const types = @import("../domain/types.zig");
const person_mod = @import("../domain/person.zig");
const unit_mod = @import("../domain/unit.zig");
const chassis_mod = @import("../domain/chassis.zig");
const force_mod = @import("../domain/force.zig");
const hq_mod = @import("../domain/hq.zig");
const contract_mod = @import("../domain/contract.zig");
const clock_mod = @import("../domain/clock.zig");
const rng_mod = @import("rng.zig");
const events_mod = @import("../domain/events.zig");
const battle_report_mod = @import("../domain/battle_report.zig");
const battle_phase_mod = @import("../domain/battle_phase.zig");
const difficulty_mod = @import("../domain/difficulty.zig");
const finance_mod = @import("../econ/finance.zig");
const person_gen = @import("../gen/person_gen.zig");
const commander_mod = @import("../domain/commander.zig");
const planet_mod = @import("../domain/planet.zig");
const part_mod = @import("../domain/part.zig");
const market_mod = @import("../econ/market.zig");
const meklab = @import("../domain/meklab.zig");
const actor_mod = @import("../domain/actor.zig");
const rival_mod = @import("../domain/rival.zig");
const merc_company_mod = @import("../domain/merc_company.zig");
const world_state_mod = @import("../domain/world_state.zig");
const officer_mod = @import("../domain/officer.zig");
const artillery_dom = @import("../domain/artillery_formation.zig");
const hull_instance_mod = @import("../domain/hull_instance.zig");
const personage_mod = @import("../domain/personage.zig");
const conflict_mod = @import("../domain/conflict.zig");
const news_mod = @import("../domain/news.zig");

pub const Config = struct {
    seed: u64 = 3025,
    start_funds: types.CBills = 10_000_000,
    start_date: clock_mod.Date = clock_mod.Date.campaign_default,
};

/// Where money lives (ARCH §11): the outfit's central treasury,
/// an HQ's funds, or a deployed company's operating fund. Spending resolves
/// where the spender stands — the treasury cannot teleport.
pub const Treasury = union(enum) {
    outfit,
    hq: types.HqId,
    company: types.ForceId,

    /// Ledger/log tags, so per-entity books stay filterable.
    pub fn tags(self: Treasury) LogCtx {
        return switch (self) {
            .outfit => .{},
            .hq => |id| .{ .hq = id },
            .company => |id| .{ .company = id },
        };
    }

    /// The treasury that pays for a site's logistics.
    pub fn ofSite(site: types.Site) Treasury {
        return switch (site) {
            .outfit => .outfit,
            .hq => |id| .{ .hq = id },
            .company => |id| .{ .company = id },
        };
    }
};

/// Money in transit between treasuries (courier aboard scheduled transport).
pub const FundCourier = struct {
    to: Treasury,
    amount: types.CBills,
    sent_day: u32,
    eta_day: u32,

    /// The courier is credited by `day` (`tick.runTravel`).
    pub fn landsBy(self: FundCourier, day: u32) bool {
        return day >= self.eta_day;
    }
};

/// "Keep this entity topped up to `floor`, moving at most `monthly_cap`" —
/// executed automatically on payday via the same delayed couriers.
pub const StandingPolicy = struct {
    entity: Treasury,
    floor: types.CBills,
    monthly_cap: types.CBills,
    /// Dispatched so far this month (policies are checked daily, the cap
    /// is per month; reset on payday).
    sent_this_month: types.CBills = 0,
};

/// "Keep this company's field stores above `min_days` of provisions":
/// when they drop under, `tons` are shipped from its home warehouse over
/// the supply link. One inbound shipment at a time.
pub const SupplyPolicy = struct {
    company: types.ForceId,
    /// Safety days of provisions to hold past the line's transit.
    min_days: u16,
    /// Cap on one shipment in tons (0 = the plan decides).
    tons: u32,
    /// Munition target in battles' worth per family; 0 = derive from the
    /// supply line: 1 + ceil(transit/15) battles as the floor, floor + 2 as the target.
    ammo_battles: u8 = 0,
};

/// "Keep this warehouse stocked": when an HQ's count of `part_key` drops
/// under `min`, enough is ordered (components: fabricated when the HQ has a
/// bay) to bring it back to `target`. Checked daily; one order per line in
/// flight, and a failed sourcing roll is not retried for a week.
pub const StockPolicy = struct {
    hq: types.HqId,
    part_key: []const u8,
    min: u32,
    target: u32,
};

/// Campaign counters.
pub const Stats = struct {
    battles_won: u32 = 0,
    battles_drawn: u32 = 0,
    battles_lost: u32 = 0,
    hulls_lost: u32 = 0,
    hulls_salvaged: u32 = 0,
    people_kia: u32 = 0,
    enemy_bv_destroyed: u64 = 0,

    /// Nothing counted yet: a new campaign, or a save without counter rows
    /// (the loader recounts those from the log).
    pub fn isEmpty(self: Stats) bool {
        return self.battles_won + self.battles_drawn + self.battles_lost + self.hulls_salvaged == 0;
    }
};

pub const RatingSnapshot = struct { year: i32, score: i32 };

pub const LogCategory = enum {
    battle,
    decision,
    delivery,
    contract,
    medical,
    training,
    rotation,
    finance,
    construction,
    market,
    misc,
    /// The political world: conflicts discovered, fought and resolved
    /// (docs/p5d-conflict-world-design.md §F, §K).
    politics,
};

pub const LogCtx = struct {
    company: types.ForceId = .none,
    hq: types.HqId = .none,
    contract: types.ContractId = .none,
};

/// Structured campaign log entry: every entry tagged so any entity's
/// history is a filter, not an archaeology dig.
pub const LogEntry = struct {
    day: u32,
    category: LogCategory,
    company: types.ForceId = .none,
    hq: types.HqId = .none,
    contract: types.ContractId = .none,
    text: []const u8,

    pub fn matches(self: *const LogEntry, filter: LogFilter) bool {
        return switch (filter) {
            .all => true,
            .category => |c| self.category == c,
            .company => |id| self.company == id,
            .hq => |id| self.hq == id,
            .contract => |id| self.contract == id,
        };
    }
};

pub const LogFilter = union(enum) {
    all,
    category: LogCategory,
    company: types.ForceId,
    hq: types.HqId,
    contract: types.ContractId,
};

/// Mek bay work: jobs hold a bay slot for a span of days; they
/// wait in queue when the bays are full.
pub const BayJobKind = enum { depot_repair, reactivation, fabrication, refit, artillery_depot_repair };

pub const BayJob = struct {
    hq: types.HqId,
    kind: BayJobKind,
    unit: types.UnitId = .none,
    artillery: types.ArtilleryFormationId = .none,
    item_key: []const u8 = "", // component being fabricated
    duration_days: u32,
    queued_day: u32,
    started_day: ?u32 = null,
    done_day: ?u32 = null,
    cost: types.CBills = 0, // labor posted to the HQ at completion
};

/// A hiring-hall candidate: the generated person, held for
/// the player to hire (with a signing bonus) before they move on.
pub const Candidate = struct {
    /// Typed identity: assigned at generation; survives save/load (rule 56).
    id: types.CandidateId,
    hq: types.HqId,
    spec: person_gen.GeneratedPerson,
    asking_bonus: types.CBills,
    listed_day: u32,
    expires_day: u32,
};

pub const UnitTransfer = struct {
    unit: types.UnitId,
    to_company: types.ForceId,
    eta_day: u32,
};

pub const FactionCooling = struct {
    faction: []const u8,
    until_day: u32,
};

/// A MekLab refit plan: edits staged against a hull, validated
/// on demand, committed into a bay job.
pub const RefitPlan = struct {
    unit: types.UnitId,
    ops: std.ArrayListUnmanaged(meklab.RefitOp) = .empty,
    committed: bool = false,
};

/// One decision kind's history: last day it fired, the last answer, and
/// how many times running that same answer was given.
pub const EventMemory = struct { last_day: u32 = 0, last_choice: u8 = 0, streak: u8 = 0 };

pub const GameState = struct {
    pub const LifecycleArena = struct {
        arena: std.heap.ArenaAllocator,
    };

    arena: std.heap.ArenaAllocator,
    /// The current lifecycle commit owns the collections installed by that
    /// transaction. Its predecessor is released only after its replacement is
    /// complete, so live collection pointers never outlast their allocator.
    lifecycle_arena: ?*LifecycleArena = null,
    /// Reclaimable owner for the faction-roster map installed by
    /// black-market monthly work. It is replaced only after its successor
    /// map is fully prepared.
    faction_roster_lifecycle_arena: ?*LifecycleArena = null,
    rng: rng_mod.Rng,
    clock: clock_mod.Clock,
    funds: types.CBills,
    reputation: i32 = 0,
    /// Player-set identity (ARCH §5); companies carry their own in Force.
    outfit_name: []const u8 = "Provisional Mercenary Command",
    /// The player's chosen company logo (a data/logos catalog key), reserved so
    /// no NPC merc company — seeded or spawned — ever uses it. "" = the player
    /// picked no catalog logo (preset or custom import); nothing is reserved.
    player_logo_key: []const u8 = "",
    /// The player character (character creation): origin decides where the
    /// outfit stands up; profession grants one 2% edge (commander.zig).
    commander: ?commander_mod.Commander = null,
    /// Row id in the save store's campaign registry; 0 = never saved.
    campaign_id: i64 = 0,
    /// Set when the treasury went negative beyond what loans and sales
    /// could cover: game over. Persisted; advancing refuses.
    bankrupt: bool = false,
    /// The medbay admits the wounded itself each morning instead of waiting for the commander's signature (an untreated-wounded
    /// warning never blocks the turn while this is on).
    auto_admit: bool = false,
    /// Share of contract profit paid out to shareholders at completion
    /// (AtB shares); the owner sets it with `shares <pct>`.
    share_profit_bp: types.Bp = @import("../domain/tuning.zig").t.person.share_profit_default_bp,
    ledger: finance_mod.Ledger = .{},
    event_queue: events_mod.EventQueue = .{},

    people: std.AutoArrayHashMapUnmanaged(types.PersonId, person_mod.Person) = .empty,
    units: std.AutoArrayHashMapUnmanaged(types.UnitId, unit_mod.Unit) = .empty,
    forces: std.AutoArrayHashMapUnmanaged(types.ForceId, force_mod.Force) = .empty,
    hqs: std.AutoArrayHashMapUnmanaged(types.HqId, hq_mod.Hq) = .empty,
    retired_hqs: std.AutoArrayHashMapUnmanaged(types.HqId, hq_mod.RetiredHq) = .empty,
    contracts: std.AutoArrayHashMapUnmanaged(types.ContractId, contract_mod.Contract) = .empty,
    /// Current contract market offers (replaced wholesale each refresh).
    contract_offers: std.ArrayListUnmanaged(contract_mod.Contract) = .empty,
    /// Site market board at the HQ (replaced each monthly refresh).
    market_listings: std.ArrayListUnmanaged(market_mod.Listing) = .empty,
    loans: std.ArrayListUnmanaged(finance_mod.Loan) = .empty,
    /// The outfit depot's stock (the fallback site before any HQ exists),
    /// keyed by catalog part_key.
    spare_parts: std.StringArrayHashMapUnmanaged(u32) = .empty,
    part_orders: std.ArrayListUnmanaged(part_mod.AcquisitionOrder) = .empty,
    /// Structured campaign log — newest last.
    event_log: std.ArrayListUnmanaged(LogEntry) = .empty,
    /// Stamped onto each resolved engagement, so an AAR's lines
    /// can be gathered by battle rather than by reading their prefix.
    next_battle_id: u32 = 1,
    /// Every resolved engagement as a structured campaign record.
    battle_reports: battle_report_mod.Journal = .{},
    /// Engagements the commander has started and not finished, at most one
    /// (the battle lock refuses a second): the orders given and the pauses
    /// they reached (ARCH §7 "The phased engagement").
    battles_in_progress: std.ArrayListUnmanaged(battle_phase_mod.BattleInProgress) = .empty,
    /// Hulls the enemy dragged off a field we lost: off the books
    /// but not struck off, so a recovery raid has something to win back.
    held_hulls: std.ArrayListUnmanaged(unit_mod.HeldHull) = .empty,
    /// Money in transit between treasuries.
    fund_couriers: std.ArrayListUnmanaged(FundCourier) = .empty,
    /// Standing top-up policies, checked daily under a monthly cap.
    policies: std.ArrayListUnmanaged(StandingPolicy) = .empty,
    /// Automatic provisions resupply for deployed companies.
    supply_policies: std.ArrayListUnmanaged(SupplyPolicy) = .empty,
    stock_policies: std.ArrayListUnmanaged(StockPolicy) = .empty,
    /// Mek bay queues across all HQs.
    bay_jobs: std.ArrayListUnmanaged(BayJob) = .empty,
    /// Hiring-hall boards, churned daily.
    candidates: std.ArrayListUnmanaged(Candidate) = .empty,
    /// Supply links between HQs.
    hq_links: std.ArrayListUnmanaged(@import("../domain/hq_link.zig").HqLink) = .empty,
    /// Units in transit between companies.
    unit_transfers: std.ArrayListUnmanaged(UnitTransfer) = .empty,
    /// Employer factions that remember a breach: thinner,
    /// cheaper offers from them until the day passes.
    faction_cooling: std.ArrayListUnmanaged(FactionCooling) = .empty,
    /// Standing with each house, −100…100; absent = 0.
    faction_standing: std.StringArrayHashMapUnmanaged(i32) = .empty,
    /// Difficulty: scales the economy and the opposition; regular
    /// is the game as tuned. Chosen in Settings, persisted per campaign.
    difficulty: difficulty_mod.Level = .regular,
    /// Event memory: when each decision kind last fired and
    /// how the player has been answering it — cooldowns and standing orders
    /// (sim/contract_events.zig).
    event_memory: std.AutoArrayHashMapUnmanaged(events_mod.EventKind, EventMemory) = .empty,
    /// Campaign counters for the summary screen: what the log
    /// remembers in aggregate. Persisted as meta ints.
    stats: Stats = .{},
    /// The Dragoons rating on every New Year's Day.
    rating_history: std.ArrayListUnmanaged(RatingSnapshot) = .empty,
    /// MekLab refit plans, staged and committed.
    refit_plans: std.ArrayListUnmanaged(RefitPlan) = .empty,

    /// Persistent contract-introduced actors (P4i).
    actors: std.AutoArrayHashMapUnmanaged(types.ActorId, actor_mod.Actor) = .empty,

    /// Persistent rival companies (P4i).
    rivals: std.AutoArrayHashMapUnmanaged(types.RivalId, rival_mod.Rival) = .empty,

    /// Persistent world merc companies (P3e entity split, docs/p3c-economy-design.md §8).
    /// Empty until P3e.5 seeds it — no producer this increment.
    merc_companies: std.AutoArrayHashMapUnmanaged(types.MercCompanyId, merc_company_mod.MercCompany) = .empty,

    /// Persistent officer arcs (P4i).
    officer_arcs: std.AutoArrayHashMapUnmanaged(types.OfficerArcId, officer_mod.OfficerArc) = .empty,

    /// Persistent hull instances: the lifecycle record of each physical hull (P3c).
    hull_instances: std.AutoArrayHashMapUnmanaged(types.HullInstanceId, hull_instance_mod.HullInstance) = .empty,

    /// Per-engagement combat records for each hull instance that fought (P3c.2).
    /// Flat child-row list; each record carries its own hull_instance_id.
    hull_combat_records: std.ArrayListUnmanaged(hull_instance_mod.HullCombatRecord) = .empty,

    /// Maintenance log entries: one per queued depot repair or loadout refit (P3c.3).
    /// Flat child-row list; each entry carries its own hull_instance_id.
    maintenance_entries: std.ArrayListUnmanaged(hull_instance_mod.MaintenanceEntry) = .empty,

    /// Append-only ownership provenance chain, one interval row per owner
    /// handover (P3c.4). Flat child-row list; each row carries its hull_instance_id.
    hull_ownership_history: std.ArrayListUnmanaged(hull_instance_mod.HullOwnershipHistory) = .empty,

    /// Living faction hull pools (P3e.3, docs/p3c-economy-design.md §2). Keyed
    /// by FactionRow.key; the value is the ordered set of HullInstance ids the
    /// faction currently owns. A key is present iff it owns ≥1 hull (an empty
    /// pool is map absence). Empty at campaign start until P3e.4 seeds it. This
    /// is the canonical source of which hulls a faction owns; HullInstance.owner
    /// (.faction) is the per-hull mirror, and the two are kept consistent by the
    /// producers added in P3e.4/P3e.5 (rule 20).
    faction_rosters: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(types.HullInstanceId)) = .empty,

    /// Persistent world personages (docs/p5d-conflict-world-design.md §B).
    /// With a commander, exactly one active ruler per hiring world and one
    /// active leader per leader-bearing faction, beside any deposed rulers
    /// (decision N13); without one, none (`personages.validate`).
    personages: std.AutoArrayHashMapUnmanaged(types.PersonageId, personage_mod.Personage) = .empty,
    /// Relations between personages, in generation order, then in the
    /// order resolutions and intrigues added them (§B relations);
    /// `(from, to, kind)` is each one's identity (`personage_relations.validate`).
    personage_relations: std.ArrayListUnmanaged(personage_mod.Relation) = .empty,
    /// The player's standing with each personage, −100…100, in the order
    /// first moved; absent = 0 (docs/p5d-conflict-world-design.md §B
    /// `standing_with_player`; decision N5; `personages.standingWith`).
    personage_standing: std.AutoArrayHashMapUnmanaged(types.PersonageId, i32) = .empty,
    /// Every intrigue that happened, in id order
    /// (docs/p5d-conflict-world-design.md §K; decisions N7, N8;
    /// `intrigue.validate`). Keys and text live in the campaign arena.
    intrigues: std.AutoArrayHashMapUnmanaged(types.IntrigueId, personage_mod.Intrigue) = .empty,
    /// Every conflict opened, resolved ones included, in id order
    /// (docs/p5d-conflict-world-design.md §C; `politics.validate`).
    conflicts: std.AutoArrayHashMapUnmanaged(types.ConflictId, conflict_mod.Conflict) = .empty,
    /// Every beat that happened to a conflict, in (day, `ConflictId`)
    /// order (docs/p5d-conflict-world-design.md §K; decisions B3, B7;
    /// `politics.validate`). Keys and text live in the campaign arena.
    conflict_beats: std.ArrayListUnmanaged(conflict_mod.Beat) = .empty,
    /// Every pending NPC bid on an offensive conflict's side, one per side
    /// at most, in (`ConflictId`, side) order (docs/p5d-conflict-world-design.md
    /// §G "Competition for positions"; decisions O1, O2;
    /// `competition.validate`). A bid leaves on its fill day.
    position_bids: std.ArrayListUnmanaged(conflict_mod.PositionBid) = .empty,
    /// Every news item the outfit heard, in id (emission) order
    /// (docs/p5d-conflict-world-design.md §K "News"; `news.validate`).
    /// Text and keys live in the campaign arena.
    news_items: std.AutoArrayHashMapUnmanaged(types.NewsId, news_mod.NewsItem) = .empty,

    /// Persistent bounded per-world state, keyed by planet_key (P4h.4).
    world_states: std.StringArrayHashMapUnmanaged(world_state_mod.WorldState) = .empty,

    artillery_formations: std.AutoArrayHashMapUnmanaged(types.ArtilleryFormationId, artillery_dom.Formation) = .empty,
    artillery_offers: std.ArrayListUnmanaged(artillery_dom.Offer) = .empty,
    /// Persisted successful population-service checkpoint; null before first pass.
    last_artillery_service_day: ?u32 = null,
    next_artillery_formation_id: u32 = 1,
    next_artillery_offer_id: u32 = 1,

    next_person_id: u32 = 1,
    next_unit_id: u32 = 1,
    next_force_id: u32 = 1,
    next_hq_id: u32 = 1,
    next_contract_id: u32 = 1,
    next_listing_id: u32 = 1,
    next_candidate_id: u32 = 1,
    next_loan_id: u32 = 1,
    next_operation_id: u32 = 1,
    next_actor_id: u32 = 1,
    next_rival_id: u32 = 1,
    next_merc_company_id: u32 = 1,
    next_officer_arc_id: u32 = 1,
    next_hull_instance_id: u32 = 1,
    next_personage_id: u32 = 1,
    next_conflict_id: u32 = 1,
    next_news_id: u32 = 1,
    next_intrigue_id: u32 = 1,

    pub fn init(gpa: std.mem.Allocator, config: Config) GameState {
        return .{
            .arena = std.heap.ArenaAllocator.init(gpa),
            .rng = rng_mod.Rng.init(config.seed),
            .clock = .{ .date = config.start_date },
            .funds = config.start_funds,
        };
    }

    pub fn deinit(self: *GameState) void {
        self.destroyLifecycleArena(self.lifecycle_arena);
        self.destroyLifecycleArena(self.faction_roster_lifecycle_arena);
        self.arena.deinit();
    }

    /// The difficulty row in force.
    pub fn diff(self: *const GameState) *const difficulty_mod.Row {
        return difficulty_mod.get(self.difficulty);
    }

    /// Scratch that is freed before the caller returns (a per-call arena,
    /// a temporary map): the campaign arena's backing allocator, so the
    /// memory really comes back. Anything that outlives the call uses
    /// `allocator()`.
    pub fn scratch(self: *GameState) std.mem.Allocator {
        return self.arena.child_allocator;
    }

    /// All campaign-lifetime allocations come from here.
    pub fn allocator(self: *GameState) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// Creates reclaimable storage pending an atomic commit. Callers discard it
    /// on preparation failure or install it after every live pointer has moved.
    pub fn lifecycleArena(self: *GameState) !*LifecycleArena {
        const lifecycle = try self.scratch().create(LifecycleArena);
        lifecycle.* = .{ .arena = std.heap.ArenaAllocator.init(self.scratch()) };
        return lifecycle;
    }

    /// Release uncommitted lifecycle storage after preparation fails.
    pub fn discardLifecycleArena(self: *GameState, lifecycle: *LifecycleArena) void {
        lifecycle.arena.deinit();
        self.scratch().destroy(lifecycle);
    }

    /// Install fully prepared lifecycle storage without allocation.
    pub fn replaceLifecycleArena(self: *GameState, lifecycle: *LifecycleArena) void {
        const prior = self.lifecycle_arena;
        self.lifecycle_arena = lifecycle;
        self.destroyLifecycleArena(prior);
    }

    /// Install a prepared faction-roster map owner after assigning its map.
    pub fn replaceFactionRosterLifecycleArena(self: *GameState, lifecycle: *LifecycleArena) void {
        const prior = self.faction_roster_lifecycle_arena;
        self.faction_roster_lifecycle_arena = lifecycle;
        self.destroyLifecycleArena(prior);
    }

    fn destroyLifecycleArena(self: *GameState, lifecycle: ?*LifecycleArena) void {
        if (lifecycle) |owned| {
            owned.arena.deinit();
            self.scratch().destroy(owned);
        }
    }

    // ---------------------------------------------------------------- money

    /// A validated ledger posting whose commit cannot allocate. The caller owns
    /// the prepared value only for its operation boundary.
    pub const PreparedTreasuryPosting = struct {
        treasury: Treasury,
        txn: finance_mod.Transaction,
    };

    /// Validate a named treasury and reserve its ledger destination for one
    /// posting. Preparation changes no gameplay value.
    pub fn prepareTreasuryPosting(self: *GameState, treasury: Treasury, txn: finance_mod.Transaction) !PreparedTreasuryPosting {
        switch (treasury) {
            .outfit => {},
            .hq => |id| if (!self.hqs.contains(id)) return error.UnknownTreasury,
            .company => |id| if (!self.forces.contains(id)) return error.UnknownTreasury,
        }
        try self.reserveLedger(1);
        return .{ .treasury = treasury, .txn = txn };
    }

    /// Append a prepared ledger entry and apply its balance delta. The named
    /// treasury was validated and ledger capacity reserved by preparation.
    pub fn commitTreasuryPosting(self: *GameState, prepared: PreparedTreasuryPosting) void {
        self.ledger.transactions.appendAssumeCapacity(prepared.txn);
        switch (prepared.treasury) {
            .outfit => self.funds += prepared.txn.amount,
            .hq => |id| self.hqs.getPtr(id).?.funds += prepared.txn.amount,
            .company => |id| self.forces.getPtr(id).?.local_funds += prepared.txn.amount,
        }
    }

    /// Post to the outfit's central treasury (the common case).
    pub fn postTransaction(self: *GameState, txn: finance_mod.Transaction) !void {
        try self.postTreasury(.outfit, txn);
    }

    /// The only way money moves: ledger entry + the named treasury's balance,
    /// in lockstep. Balances MAY go negative (obligations don't wait);
    /// purchases that should refuse instead go through `treasury.debit`.
    pub fn postTreasury(self: *GameState, treasury: Treasury, txn: finance_mod.Transaction) !void {
        const prepared = try self.prepareTreasuryPosting(treasury, txn);
        self.commitTreasuryPosting(prepared);
    }

    pub fn treasuryBalance(self: *GameState, treasury: Treasury) types.CBills {
        return switch (treasury) {
            .outfit => self.funds,
            .hq => |id| if (self.hqs.getPtr(id)) |h| h.funds else 0,
            .company => |id| if (self.forces.getPtr(id)) |f| f.local_funds else 0,
        };
    }

    // ---------------------------------------------------------------- people

    /// Hire with default skills for the role at Regular experience.
    pub fn hirePerson(self: *GameState, first: []const u8, last: []const u8, role: person_mod.Role) !types.PersonId {
        const alloc = self.allocator();
        var p: person_mod.Person = .{
            .id = @enumFromInt(0), // overwritten by commitPerson
            .first_name = try alloc.dupe(u8, first),
            .last_name = try alloc.dupe(u8, last),
            .role = role,
            .recruited_day = self.clock.day_index,
        };
        const s = role.skillSlots();
        if (s.primary) |k| try p.skills.put(alloc, k, 4);
        if (s.secondary) |k| try p.skills.put(alloc, k, 5);
        return self.commitPerson(p);
    }

    /// Put a fully prepared person on the books under the next id. The people
    /// map is the only fallible step and is reserved before any mutation, so a
    /// failure leaves `next_person_id` and the map untouched (rule 11).
    pub fn commitPerson(self: *GameState, prepared: person_mod.Person) !types.PersonId {
        const id: types.PersonId = @enumFromInt(self.next_person_id);
        try self.people.ensureUnusedCapacity(self.allocator(), 1);
        var p = prepared;
        p.id = id;
        self.people.putAssumeCapacity(id, p);
        self.next_person_id += 1;
        return id;
    }

    pub fn person(self: *GameState, id: types.PersonId) ?*person_mod.Person {
        return self.people.getPtr(id);
    }

    /// Reserve capacity in `actors`, then write the prepared actor using the
    /// next_actor_id assigned by the caller's commit phase (P4i, rules 7, 11-13).
    /// The prepared actor must already carry the correct id (set by the caller).
    /// `ensureUnusedCapacity` is the only fallible step; the put is infallible.
    pub fn commitActor(self: *GameState, prepared: actor_mod.Actor) !void {
        try self.actors.ensureUnusedCapacity(self.allocator(), 1);
        self.actors.putAssumeCapacity(prepared.id, prepared);
    }

    pub fn actor(self: *GameState, id: types.ActorId) ?*actor_mod.Actor {
        return self.actors.getPtr(id);
    }

    /// Reserve capacity in `rivals`, then write the prepared rival using the
    /// next_rival_id assigned by the caller's commit phase (P4i, rules 7, 11-13).
    /// The prepared rival must already carry the correct id (set by the caller).
    /// `ensureUnusedCapacity` is the only fallible step; the put is infallible.
    pub fn commitRival(self: *GameState, prepared: rival_mod.Rival) !void {
        try self.rivals.ensureUnusedCapacity(self.allocator(), 1);
        self.rivals.putAssumeCapacity(prepared.id, prepared);
    }

    pub fn rival(self: *GameState, id: types.RivalId) ?*rival_mod.Rival {
        return self.rivals.getPtr(id);
    }

    /// Reserve capacity in `officer_arcs`, then write the prepared arc using the
    /// next_officer_arc_id assigned by the caller's commit phase (P4i, rules 7, 11-13).
    /// The prepared arc must already carry the correct id (set by the caller).
    /// `ensureUnusedCapacity` is the only fallible step; the put is infallible.
    pub fn commitOfficerArc(self: *GameState, prepared: officer_mod.OfficerArc) !void {
        try self.officer_arcs.ensureUnusedCapacity(self.allocator(), 1);
        self.officer_arcs.putAssumeCapacity(prepared.id, prepared);
    }

    pub fn officerArc(self: *GameState, id: types.OfficerArcId) ?*officer_mod.OfficerArc {
        return self.officer_arcs.getPtr(id);
    }

    /// Return a pointer to the world state for this planet_key, or null if none yet.
    pub fn worldState(self: *GameState, planet_key: []const u8) ?*world_state_mod.WorldState {
        return self.world_states.getPtr(planet_key);
    }

    /// Room for `n` more ledger entries, so the next `n` postings cannot
    /// fail.
    pub fn reserveLedger(self: *GameState, n: usize) !void {
        try self.ledger.transactions.ensureUnusedCapacity(self.allocator(), n);
    }

    /// Room for `n` more log entries, so the next `n` event_log appends
    /// cannot fail on list capacity.
    pub fn reserveLog(self: *GameState, n: usize) !void {
        try self.event_log.ensureUnusedCapacity(self.allocator(), n);
    }

    /// Room for `n` more fund couriers, so the next `n` courier appends
    /// cannot fail.
    pub fn reserveCourier(self: *GameState, n: usize) !void {
        try self.fund_couriers.ensureUnusedCapacity(self.allocator(), n);
    }

    /// Put a prepared HQ on the books under the next id. Cannot fail once
    /// `hqs` has room for it.
    pub fn commitHq(self: *GameState, prepared: hq_mod.Hq) types.HqId {
        var hq = prepared;
        hq.id = @enumFromInt(self.next_hq_id);
        self.next_hq_id += 1;
        self.hqs.putAssumeCapacity(hq.id, hq);
        return hq.id;
    }

    /// Primitive creation boundary: no reused permanent identity or overflowing
    /// next counter. Policy and allocation preparation remain in founding.
    pub fn checkNextHqId(self: *const GameState) error{ HqIdExhausted, CorruptSave }!void {
        if (self.next_hq_id == 0) return error.CorruptSave;
        if (self.next_hq_id == std.math.maxInt(u32)) return error.HqIdExhausted;
        const id: types.HqId = @enumFromInt(self.next_hq_id);
        if (self.hqs.contains(id) or self.retired_hqs.contains(id)) return error.CorruptSave;
        for (self.hqs.keys()) |owned| if (@intFromEnum(owned) >= self.next_hq_id) return error.CorruptSave;
        for (self.retired_hqs.keys()) |owned| if (@intFromEnum(owned) >= self.next_hq_id) return error.CorruptSave;
    }

    /// Historical identity access only. Operational callers use `hqs`.
    pub fn historicalHqName(self: *const GameState, id: types.HqId) ?[]const u8 {
        if (self.hqs.get(id)) |h| return h.name;
        if (self.retired_hqs.get(id)) |h| return h.name;
        return null;
    }

    /// The HQ that supplies a force: its company's assignment, else the seat
    /// of the company's outfit (`seatOf`), which for a merc company is its
    /// base HQ. A force that names no company falls back to the player's
    /// seat.
    pub fn homeHqFor(self: *GameState, force_id: types.ForceId) types.HqId {
        const co = self.companyOf(force_id);
        if (self.forces.getPtr(co)) |f| {
            if (f.supplying_hq != .none and self.hqs.getPtr(f.supplying_hq) != null) return f.supplying_hq;
            return self.seatOf(f.outfit);
        }
        return self.seat();
    }

    /// The HQ a person lives at: the one they are posted to, else their
    /// company's home HQ. Training and weekly rest read this.
    pub fn homeHqOf(self: *GameState, p: *const person_mod.Person) types.HqId {
        if (p.posted_hq != .none and self.hqs.getPtr(p.posted_hq) != null) return p.posted_hq;
        return self.homeHqFor(p.assigned_force);
    }

    /// The HQ whose training ground a person trains at: their home HQ,
    /// when it has one (`Hq.supportsTraining`).
    pub fn trainingHqFor(self: *GameState, p: *const person_mod.Person) ?types.HqId {
        const id = self.homeHqOf(p);
        const hq = self.hqs.getPtr(id) orelse return null;
        return if (hq.supportsTraining()) id else null;
    }

    /// Append a tagged, formatted entry (with the campaign date) to the log.
    pub fn log(self: *GameState, category: LogCategory, ctx: LogCtx, comptime fmt: []const u8, args: anytype) !void {
        var date_buf: [10]u8 = undefined;
        const line = try std.fmt.allocPrint(
            self.allocator(),
            "{s} " ++ fmt,
            .{self.clock.date.text(&date_buf)} ++ args,
        );
        try self.event_log.append(self.allocator(), .{
            .day = self.clock.day_index,
            .category = category,
            .company = ctx.company,
            .hq = ctx.hq,
            .contract = ctx.contract,
            .text = line,
        });
    }

    /// Format and reserve one log entry without changing the campaign.
    pub fn prepareLog(self: *GameState, category: LogCategory, ctx: LogCtx, comptime fmt: []const u8, args: anytype) !LogEntry {
        var date_buf: [10]u8 = undefined;
        const text = try std.fmt.allocPrint(
            self.allocator(),
            "{s} " ++ fmt,
            .{self.clock.date.text(&date_buf)} ++ args,
        );
        try self.reserveLog(1);
        return .{ .day = self.clock.day_index, .category = category, .company = ctx.company, .hq = ctx.hq, .contract = ctx.contract, .text = text };
    }

    /// Append a prepared log entry without allocation.
    pub fn commitLog(self: *GameState, entry: LogEntry) void {
        self.event_log.appendAssumeCapacity(entry);
    }

    /// Log entries prepared with a single campaign-arena allocation that holds
    /// their text and, when event_log lacks room, its grown storage. Valid
    /// until event_log next changes; `commitLogBatch` publishes it.
    pub const PreparedLogBatch = struct {
        log_len: usize,
        count: usize,
        /// event_log's replacement storage holding its current entries and the
        /// batch; null when the batch fits event_log's spare capacity.
        storage: ?[]LogEntry,
    };

    /// Prepare one entry per body, dated today under `category` and `ctx`.
    /// Bodies are copied, so they may live in any allocator. The one
    /// allocation is the only fallible step: on failure neither the campaign
    /// arena nor event_log has changed (rules 11–13).
    pub fn prepareLogBatch(self: *GameState, category: LogCategory, ctx: LogCtx, bodies: []const []const u8) !PreparedLogBatch {
        const log_len = self.event_log.items.len;
        if (bodies.len == 0) return .{ .log_len = log_len, .count = 0, .storage = null };
        var date_buf: [10]u8 = undefined;
        const date = self.clock.date.text(&date_buf);
        var text_bytes: usize = 0;
        for (bodies) |body| text_bytes += date.len + 1 + body.len;
        const needed = log_len + bodies.len;
        const capacity: usize = if (needed <= self.event_log.capacity) 0 else std.ArrayListUnmanaged(LogEntry).growCapacity(needed);
        const entry_bytes = capacity * @sizeOf(LogEntry);
        const block = try self.allocator().alignedAlloc(u8, .of(LogEntry), entry_bytes + text_bytes);

        const storage: ?[]LogEntry = if (capacity == 0) null else blk: {
            const entries: [*]LogEntry = @ptrCast(block.ptr);
            @memcpy(entries[0..log_len], self.event_log.items);
            break :blk entries[0..capacity];
        };
        // Unpublished room: event_log's spare capacity or the new storage.
        const room: []LogEntry = (storage orelse self.event_log.allocatedSlice())[log_len..needed];
        var text = block[entry_bytes..];
        for (bodies, room) |body, *entry| {
            const line = text[0 .. date.len + 1 + body.len];
            @memcpy(line[0..date.len], date);
            line[date.len] = ' ';
            @memcpy(line[date.len + 1 ..], body);
            text = text[line.len..];
            entry.* = .{ .day = self.clock.day_index, .category = category, .company = ctx.company, .hq = ctx.hq, .contract = ctx.contract, .text = line };
        }
        return .{ .log_len = log_len, .count = bodies.len, .storage = storage };
    }

    /// Publish a prepared batch without allocation.
    pub fn commitLogBatch(self: *GameState, prepared: PreparedLogBatch) void {
        std.debug.assert(self.event_log.items.len == prepared.log_len);
        if (prepared.storage) |storage| self.event_log = .{ .items = storage[0..prepared.log_len], .capacity = storage.len };
        self.event_log.items.len += prepared.count;
    }

    // ------------------------------------------- physical stock
    // Stock lives at sites: the outfit's fallback depot (pre-HQ), each HQ's
    // warehouse (capped by warehouse level), each deployed company's field
    // stores (capped by its logistics trucks). Pallets have tonnage.

    pub fn stockMap(self: *GameState, site: types.Site) ?*std.StringArrayHashMapUnmanaged(u32) {
        return switch (site) {
            .outfit => &self.spare_parts,
            .hq => |id| if (self.hqs.getPtr(id)) |h| &h.stock else null,
            .company => |id| if (self.forces.getPtr(id)) |f| &f.stock else null,
        };
    }

    /// The player's seat (`seatOf(.player)`). Every rule that reads a
    /// seat-level attribute of the player's outfit calls this; use
    /// `seatPlanetKey` for the seat's world.
    pub fn seat(self: *const GameState) types.HqId {
        return self.seatOf(.player);
    }

    /// `outfit`'s seat: its first HQ (lowest insertion order), or `.none`
    /// while it holds none. A merc company's seat is its base HQ
    /// (`rivals.mercCompanyBaseHq`; docs/p5d-conflict-world-design.md R6b-D3).
    pub fn seatOf(self: *const GameState, outfit: types.Outfit) types.HqId {
        for (self.hqs.values()) |*h| if (std.meta.eql(h.outfit, outfit)) return h.id;
        return .none;
    }

    /// The planet key of the outfit's seat HQ, or null while there is none.
    /// One owner for every rule that needs the seat's world (C10 E1).
    pub fn seatPlanetKey(self: *GameState) ?[]const u8 {
        const s = self.seat();
        return if (self.hqs.getPtr(s)) |h| h.planet_key else null;
    }

    /// The outfit's seat HQ, or the outfit depot while there is none.
    pub fn defaultSite(self: *GameState) types.Site {
        const s = self.seat();
        return if (s != .none) .{ .hq = s } else .outfit;
    }

    /// A force's home warehouse: its supplying HQ, else the seat.
    pub fn homeSiteFor(self: *GameState, force_id: types.ForceId) types.Site {
        const hq = self.homeHqFor(force_id);
        return if (hq != .none) .{ .hq = hq } else .outfit;
    }

    /// Does the outfit hold a prisoner of this house (a trade is possible)?
    pub fn holdsPrisonerOf(self: *GameState, faction: []const u8) bool {
        var it = self.people.iterator();
        while (it.next()) |e| if (e.value_ptr.ownedByPlayer() and e.value_ptr.status == .pow and std.mem.eql(u8, e.value_ptr.faction, faction)) return true;
        return false;
    }

    /// Contracts the player has taken on a world (offers excepted); another
    /// outfit's are not the player's history (`contractOwnedByPlayer`).
    pub fn contractsWorkedAt(self: *GameState, planet_key: []const u8) u32 {
        var n: u32 = 0;
        for (self.contracts.values()) |*c| if (self.contractOwnedByPlayer(c) and std.mem.eql(u8, c.planet_key, planet_key) and c.status != .offer) {
            n += 1;
        };
        return n;
    }

    pub fn standing(self: *GameState, faction: []const u8) i32 {
        return self.faction_standing.get(faction) orelse 0;
    }

    /// A clamped faction-standing update with any new map key owned before
    /// commit. `key` is null when the faction already has an entry.
    pub const PreparedStandingAdjustment = struct {
        faction: []const u8,
        value: i32,
        key: ?[]const u8,
    };

    /// Apply a standing delta to a known current value, clamped to the
    /// campaign's standing bounds (`types.standing_max`).
    pub fn adjustedStandingValue(current: i32, delta: i32) i32 {
        return std.math.clamp(current + delta, -types.standing_max, types.standing_max);
    }

    /// Calculate a clamped standing result, reserve map capacity, and own a
    /// new faction key when necessary. Preparation changes no standing value.
    pub fn prepareStandingAdjustment(self: *GameState, faction: []const u8, delta: i32) !PreparedStandingAdjustment {
        const existing = self.faction_standing.contains(faction);
        try self.faction_standing.ensureUnusedCapacity(self.allocator(), @intFromBool(!existing));
        const key = if (existing) null else try self.allocator().dupe(u8, faction);
        return .{
            .faction = faction,
            .value = adjustedStandingValue(self.standing(faction), delta),
            .key = key,
        };
    }

    /// Install a prepared standing value without allocation. The faction map
    /// capacity and any owned key were supplied by preparation.
    pub fn commitStandingAdjustment(self: *GameState, prepared: PreparedStandingAdjustment) void {
        const entry = self.faction_standing.getOrPutAssumeCapacity(prepared.faction);
        if (!entry.found_existing) entry.key_ptr.* = prepared.key.?;
        entry.value_ptr.* = prepared.value;
    }

    /// Move a house's standing by `delta`, clamped to ±100; logged by the caller.
    pub fn adjustStanding(self: *GameState, faction: []const u8, delta: i32) !i32 {
        const prepared = try self.prepareStandingAdjustment(faction, delta);
        self.commitStandingAdjustment(prepared);
        return prepared.value;
    }

    /// Is this employer faction still cooling after a breach?
    pub fn factionCooling(self: *GameState, faction: []const u8) bool {
        for (self.faction_cooling.items) |fc| {
            if (std.mem.eql(u8, fc.faction, faction) and self.clock.day_index < fc.until_day) return true;
        }
        return false;
    }

    pub fn addStock(self: *GameState, site: types.Site, key: []const u8, qty: u32) !void {
        const map = self.stockMap(site) orelse return error.UnknownSite;
        const entry = try map.getOrPut(self.allocator(), key);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* = std.math.add(u32, entry.value_ptr.*, qty) catch return error.StockOverflow;
    }

    /// Take from a site's stock; false if not enough on hand.
    pub fn takeStock(self: *GameState, site: types.Site, key: []const u8, qty: u32) bool {
        const map = self.stockMap(site) orelse return false;
        const current = map.getPtr(key) orelse return false;
        if (current.* < qty) return false;
        current.* -= qty;
        return true;
    }

    pub fn stockCount(self: *GameState, site: types.Site, key: []const u8) u32 {
        const map = self.stockMap(site) orelse return 0;
        return map.get(key) orelse 0;
    }

    // Convenience wrappers on the seat's stock (`defaultSite`).
    pub fn addSpare(self: *GameState, part_key: []const u8, qty: u32) !void {
        try self.addStock(self.defaultSite(), part_key, qty);
    }
    pub fn takeSpare(self: *GameState, part_key: []const u8, qty: u32) bool {
        return self.takeStock(self.defaultSite(), part_key, qty);
    }
    pub fn spareCount(self: *GameState, part_key: []const u8) u32 {
        return self.stockCount(self.defaultSite(), part_key);
    }

    // ----------------------------------------------------- deployment info

    /// The company a force belongs to (itself, an ancestor, or .none).
    pub fn companyOf(self: *GameState, force_id: types.ForceId) types.ForceId {
        var f = force_id;
        while (f != .none) {
            const node = self.forces.getPtr(f) orelse return .none;
            if (node.echelon == .company) return f;
            f = node.parent;
        }
        return .none;
    }

    /// The outfit a force belongs to (ARCHITECTURE.md §5 "Ownership"); the
    /// player's for `.none` or an unknown id, the pool the player's
    /// unassigned people and hulls stand in.
    pub fn forceOutfit(self: *const GameState, force_id: types.ForceId) types.Outfit {
        const f = self.forces.getPtr(force_id) orelse return .player;
        return f.outfit;
    }

    /// The outfit an HQ belongs to (ARCHITECTURE.md §5 "Ownership"); the
    /// player's for `.none` or an id no HQ holds. A board buy's scope, a
    /// bay's scope and a depot's ledger read it. Pure.
    pub fn hqOutfit(self: *const GameState, hq_id: types.HqId) types.Outfit {
        const h = self.hqs.getPtr(hq_id) orelse return .player;
        return h.outfit;
    }

    /// The outfit a stock site belongs to (ARCHITECTURE.md §5 "Ownership"):
    /// an HQ's (`hqOutfit`), a force's (`forceOutfit`), the player's for the
    /// outfit depot. Pure.
    pub fn siteOutfit(self: *const GameState, site: types.Site) types.Outfit {
        return switch (site) {
            .hq => |id| self.hqOutfit(id),
            .company => |id| self.forceOutfit(id),
            .outfit => .player,
        };
    }

    /// The outfit a contract belongs to (ARCHITECTURE.md §5 "Ownership";
    /// docs/p5d-conflict-world-design.md §L principle 3, §A "NPC company
    /// location and travel"): its assigned company's (`forceOutfit`), so the
    /// player's for an offer (no company) and for a contract whose company
    /// was disbanded (`.none`), and a merc company's for its hire
    /// (`contract_control.hireMercCompany`) on that company's force.
    /// Contracts of every outfit share `contracts` and its id counter. Pure.
    pub fn contractOutfit(self: *const GameState, c: *const contract_mod.Contract) types.Outfit {
        return self.forceOutfit(c.assigned_company);
    }

    /// The player holds this contract (`contractOutfit`). The one
    /// player-scope test for contracts (rule 3; ARCHITECTURE.md §5
    /// "Ownership"): every player rule, stop, view and command walk of
    /// `contracts` skips a contract it rejects. Pure.
    pub fn contractOwnedByPlayer(self: *const GameState, c: *const contract_mod.Contract) bool {
        return self.contractOutfit(c) == .player;
    }

    /// The player's contract `id`, or null for an id naming no contract or
    /// another outfit's (`contractOwnedByPlayer`): commands and views resolve
    /// a contract id here, so another outfit's reads as one naming nothing.
    pub fn playerContract(self: *const GameState, id: types.ContractId) ?*contract_mod.Contract {
        const c = self.contracts.getPtr(id) orelse return null;
        return if (self.contractOwnedByPlayer(c)) c else null;
    }

    /// The contract a company is currently out on (transit or active). Every
    /// outfit's: it is keyed by company, and a company's posture, world and
    /// site follow its own contract whoever owns it.
    pub fn deploymentContract(self: *GameState, company_id: types.ForceId) ?*contract_mod.Contract {
        if (company_id == .none) return null;
        var it = self.contracts.iterator();
        while (it.next()) |entry| {
            const c = entry.value_ptr;
            if (c.assigned_company == company_id and c.isRunning()) return c;
        }
        return null;
    }

    // ------------------------------------------------------ units & forces

    pub const AddUnitError = error{UnknownChassis} || std.mem.Allocator.Error;

    /// A fully allocated unit waiting for the command that requested it to
    /// commit it. Its ID is the state's next unit ID until committed.
    pub const PreparedUnit = struct { unit: unit_mod.Unit };

    /// Allocate a unit and reserve its map slot without changing campaign state.
    pub fn prepareUnit(self: *GameState, chassis_key: []const u8) AddUnitError!PreparedUnit {
        try self.units.ensureUnusedCapacity(self.allocator(), 1);
        return .{ .unit = try self.newUnit(self.allocator(), chassis_key, self.next_unit_id) };
    }

    /// A new hull of `chassis_key` under `id`, acquired today at the chassis
    /// price, its slots (`chassis.newHullSlots`) from `alloc`. Changes no
    /// campaign value.
    pub fn newUnit(self: *const GameState, alloc: std.mem.Allocator, chassis_key: []const u8, id: u32) AddUnitError!unit_mod.Unit {
        const design = chassis_mod.find(chassis_key) orelse return error.UnknownChassis;
        return .{
            .id = @enumFromInt(id),
            .chassis_key = design.key, // catalog memory is static
            .kind = design.kind,
            .acquired_day = self.clock.day_index,
            .purchase_price = design.cost,
            .slots = try chassis_mod.newHullSlots(alloc, design),
        };
    }

    /// Insert a prepared unit without allocation and return its assigned ID.
    pub fn commitPreparedUnit(self: *GameState, prepared: PreparedUnit) types.UnitId {
        self.units.putAssumeCapacity(prepared.unit.id, prepared.unit);
        self.next_unit_id += 1;
        return prepared.unit.id;
    }

    /// Units prepared together under consecutive ids from `next_unit_id`, in
    /// the order their chassis were given (storage primitive, rule 77). The
    /// caller sets owner, hull and placement fields on `units` before
    /// commit. Valid until another unit is created.
    pub const PreparedUnitBatch = struct { units: []unit_mod.Unit };

    /// Allocate one unit per chassis key (`prepareUnit`'s hull) into a list
    /// from `list_alloc` and reserve `units` capacity for all of them.
    /// Changes no campaign value: a failure leaves ids and units unchanged.
    pub fn prepareUnitBatch(self: *GameState, list_alloc: std.mem.Allocator, chassis_keys: []const []const u8) AddUnitError!PreparedUnitBatch {
        const units = try list_alloc.alloc(unit_mod.Unit, chassis_keys.len);
        for (chassis_keys, units, 0..) |key, *u, i| u.* = try self.newUnit(self.allocator(), key, self.next_unit_id + @as(u32, @intCast(i)));
        try self.units.ensureUnusedCapacity(self.allocator(), chassis_keys.len);
        return .{ .units = units };
    }

    /// Insert a prepared batch in order without allocation and advance
    /// `next_unit_id` past it.
    pub fn commitUnitBatch(self: *GameState, batch: PreparedUnitBatch) void {
        for (batch.units) |u| self.units.putAssumeCapacity(u.id, u);
        self.next_unit_id += @intCast(batch.units.len);
    }

    /// Insert a prepared unit under the next id, whatever id it was prepared
    /// with, and return that id. `units` capacity was reserved by its
    /// preparation; cannot fail.
    pub fn commitNextUnit(self: *GameState, prepared: unit_mod.Unit) types.UnitId {
        var u = prepared;
        u.id = @enumFromInt(self.next_unit_id);
        self.units.putAssumeCapacity(u.id, u);
        self.next_unit_id += 1;
        return u.id;
    }

    /// One force of a prepared batch: its parent is an earlier member of the
    /// batch (`parent` its index) or no force.
    pub const ForceSpec = struct {
        name: []const u8,
        echelon: force_mod.Echelon,
        parent: ?usize = null,
        role: force_mod.LanceRole = .unassigned,
        outfit: types.Outfit = .player,
    };

    /// Forces prepared together under consecutive ids from `next_force_id`,
    /// in spec order, each child already listed under its batch parent
    /// (storage primitive, rule 77). Valid until another force is created.
    pub const PreparedForceBatch = struct { forces: []force_mod.Force };

    /// Build one force per spec into a list from `list_alloc`: names and
    /// children lists in the campaign arena, `forces` capacity reserved.
    /// Changes no campaign value: a failure leaves ids and forces unchanged.
    pub fn prepareForceBatch(self: *GameState, list_alloc: std.mem.Allocator, specs: []const ForceSpec) !PreparedForceBatch {
        const batch = try self.newForces(self.allocator(), list_alloc, specs);
        try self.forces.ensureUnusedCapacity(self.allocator(), specs.len);
        return batch;
    }

    /// `prepareForceBatch`'s forces with their names and children lists
    /// from `alloc` and no `forces` reservation. Changes no campaign value.
    pub fn newForces(self: *const GameState, alloc: std.mem.Allocator, list_alloc: std.mem.Allocator, specs: []const ForceSpec) !PreparedForceBatch {
        const forces = try list_alloc.alloc(force_mod.Force, specs.len);
        for (specs, forces, 0..) |spec, *f, i| {
            const id = self.next_force_id + @as(u32, @intCast(i));
            if (spec.parent) |p| std.debug.assert(p < i);
            f.* = .{
                .id = @enumFromInt(id),
                .parent = if (spec.parent) |p| forces[p].id else .none,
                .name = try alloc.dupe(u8, spec.name),
                .echelon = spec.echelon,
                .role = spec.role,
                .outfit = spec.outfit,
            };
            var children: usize = 0;
            for (specs[i + 1 ..]) |later| children += @intFromBool(later.parent == i);
            try f.children.ensureTotalCapacityPrecise(alloc, children);
            if (spec.parent) |p| forces[p].children.appendAssumeCapacity(f.id);
        }
        return .{ .forces = forces };
    }

    /// Insert a prepared batch in order without allocation and advance
    /// `next_force_id` past it.
    pub fn commitForceBatch(self: *GameState, batch: PreparedForceBatch) void {
        for (batch.forces) |f| self.forces.putAssumeCapacity(f.id, f);
        self.next_force_id += @intCast(batch.forces.len);
    }

    /// Instantiate a unit from the chassis catalog: structure slots for all
    /// eight mek locations plus the design's loadout slots — so battle
    /// damage and repair tiers (ARCH §9.7) have real targets from day one.
    pub fn addUnit(self: *GameState, chassis_key: []const u8) AddUnitError!types.UnitId {
        const prepared = try self.prepareUnit(chassis_key);
        return self.commitPreparedUnit(prepared);
    }

    pub fn unit(self: *GameState, id: types.UnitId) ?*unit_mod.Unit {
        return self.units.getPtr(id);
    }

    pub fn createForce(self: *GameState, name: []const u8, echelon: force_mod.Echelon, parent: types.ForceId) !types.ForceId {
        // -- prepare: reserve capacity in every destination --
        try self.forces.ensureUnusedCapacity(self.allocator(), 1);
        // Re-fetch the parent pointer after forces map reservation, since
        // ensureUnusedCapacity may rehash and invalidate pointers into forces.
        if (self.force(parent)) |p| try p.children.ensureUnusedCapacity(self.allocator(), 1);
        const owned_name = try self.allocator().dupe(u8, name);

        // -- commit: no allocation can fail past this point --
        const id: types.ForceId = @enumFromInt(self.next_force_id);
        self.next_force_id += 1;
        self.forces.putAssumeCapacity(id, .{
            .id = id,
            .parent = parent,
            .name = owned_name,
            .echelon = echelon,
        });
        if (self.force(parent)) |p| p.children.appendAssumeCapacity(id);
        return id;
    }

    pub fn force(self: *GameState, id: types.ForceId) ?*force_mod.Force {
        return self.forces.getPtr(id);
    }

    // ------------------------------------------- the MekLab

    pub fn refitPlanFor(self: *GameState, unit_id: types.UnitId) ?*RefitPlan {
        for (self.refit_plans.items) |*p| {
            if (p.unit == unit_id) return p;
        }
        return null;
    }

    pub fn refitPlanOrCreate(self: *GameState, unit_id: types.UnitId) !*RefitPlan {
        if (self.refitPlanFor(unit_id)) |p| return p;
        try self.refit_plans.append(self.allocator(), .{ .unit = unit_id });
        return &self.refit_plans.items[self.refit_plans.items.len - 1];
    }

    /// The hull a pilot currently sits in, among the units of the pilot's
    /// own outfit (a unit's seats hold only its outfit's people,
    /// ARCHITECTURE.md §5 "Ownership"); the player's for an unknown id.
    pub fn pilotSeat(self: *GameState, person_id: types.PersonId) types.UnitId {
        const outfit: types.Outfit = if (self.people.getPtr(person_id)) |p| p.outfit else .player;
        var it = self.units.iterator();
        while (it.next()) |entry| {
            if (std.meta.eql(entry.value_ptr.outfit, outfit) and entry.value_ptr.pilot == person_id) return entry.value_ptr.id;
        }
        return .none;
    }

    /// The next engagement's id; never reused within a campaign.
    pub fn nextBattleId(self: *GameState) types.BattleId {
        const id: types.BattleId = @enumFromInt(self.next_battle_id);
        self.next_battle_id += 1;
        return id;
    }

    /// Raise the battle counter past every battle a report, a held hull or
    /// a pending decision names, so a new engagement cannot reuse an id
    /// that is still referenced. Saturates at `maxInt(u32)` rather than
    /// wrapping when any entity holds the maximum id; `reconcileCounters`
    /// in store.zig detects the saturated value and returns `error.CorruptSave`
    /// (rule 48).
    pub fn resumeBattleIds(self: *GameState) void {
        var max: u32 = 0;
        for (self.battle_reports.kept.items) |r| max = @max(max, @intFromEnum(r.id));
        for (self.held_hulls.items) |h| max = @max(max, @intFromEnum(h.battle));
        for (self.event_queue.pending.items) |ev| max = @max(max, @intFromEnum(ev.battle));
        if (max == std.math.maxInt(u32)) {
            self.next_battle_id = std.math.maxInt(u32);
            return;
        }
        self.next_battle_id = @max(self.next_battle_id, max + 1);
    }

    /// Strike a hull from the books: seats open, bay work and refit plans
    /// for it vanish, its force forgets it.
    pub fn removeUnit(self: *GameState, unit_id: types.UnitId) void {
        self.detachUnit(unit_id);
        _ = self.units.orderedRemove(unit_id);
    }

    /// The hull the enemy holds under this id, if they hold it.
    pub fn heldHull(self: *const GameState, unit_id: types.UnitId) ?*const unit_mod.HeldHull {
        for (self.held_hulls.items) |*h| if (h.unit.id == unit_id) return h;
        return null;
    }

    /// The one writer for a hull maintenance-log entry (rule 20). No-op when the
    /// unit has no linked hull instance (nothing to attach to; the command's job
    /// is unaffected). Caller MUST have reserved one slot of capacity in its
    /// prepare phase so this append cannot fail at the commit point (rule 12/13).
    pub fn appendMaintenanceEntry(self: *GameState, u: *const unit_mod.Unit, action: hull_instance_mod.MaintenanceAction, cost: types.CBills) void {
        if (u.hull_instance_id == .none) return;
        self.maintenance_entries.appendAssumeCapacity(.{
            .hull_instance_id = u.hull_instance_id,
            .day = self.clock.day_index,
            .tech = u.tech,
            .action = action,
            .description = action.describe(),
            .cost = cost,
        });
    }

    /// Create and link a new HullInstance for the unit (shared body for
    /// recordHullAcquisition and seedPreCampaignHull — rule 20/3). The caller
    /// must ensure `u.hull_instance_id == .none` before calling.
    fn linkNewHullInstance(self: *GameState, u: *unit_mod.Unit, pre_campaign: bool) !types.HullInstanceId {
        const alloc = self.allocator();
        const design = chassis_mod.find(u.chassis_key) orelse return error.UnknownChassis;
        const hid: types.HullInstanceId = @enumFromInt(self.next_hull_instance_id);
        self.next_hull_instance_id += 1;
        var inst: hull_instance_mod.HullInstance = .{
            .id = hid,
            .base_key = u.chassis_key, // static catalog memory
            .status = .active,
            .intro_year = design.intro_year,
            .pre_campaign = pre_campaign,
        };
        for (u.slots.items) |s| try inst.loadout.append(alloc, .{ .part_key = s.part_key });
        try self.hull_instances.put(alloc, hid, inst);
        u.hull_instance_id = hid;
        return hid;
    }

    /// The one writer for a runtime hull acquisition (rule 20): create and
    /// link a HullInstance for the unit if it has none, close any open
    /// ownership interval, then open a new one. prior_owner_key is duped into
    /// the campaign arena so the provenance outlives any entity it names.
    pub fn recordHullAcquisition(self: *GameState, u: *unit_mod.Unit, acq: hull_instance_mod.AcquisitionType, prior_owner_key: []const u8) !void {
        const alloc = self.allocator();
        if (u.hull_instance_id == .none) {
            _ = try self.linkNewHullInstance(u, false);
        }
        const owned_key = try alloc.dupe(u8, prior_owner_key);
        for (self.hull_ownership_history.items) |*h| {
            if (h.hull_instance_id == u.hull_instance_id and h.isOpen()) h.close(self.clock.day_index);
        }
        try self.hull_ownership_history.append(alloc, .{
            .hull_instance_id = u.hull_instance_id,
            .from_day = self.clock.day_index,
            .to_day = null,
            .acquisition_type = acq,
            .prior_owner_key = owned_key,
        });
    }

    /// A new hull and its first provenance interval, prepared so a compound
    /// purchase can commit its unit, instance, and history without allocation.
    pub const PreparedHullAcquisition = struct {
        instance: hull_instance_mod.HullInstance,
        history: hull_instance_mod.HullOwnershipHistory,
    };

    /// Prepare a new hull instance of `u`'s chassis and loadout owned by
    /// `owner`, under the next hull instance id, with its `.purchase`
    /// interval naming `prior_owner_key`. `HullInstanceIdExhausted` when no
    /// id is left. Changes no campaign value.
    pub fn prepareHullAcquisition(self: *GameState, u: *const unit_mod.Unit, prior_owner_key: []const u8, owner: hull_instance_mod.HullOwner) !PreparedHullAcquisition {
        const design = chassis_mod.find(u.chassis_key) orelse return error.UnknownChassis;
        if (self.next_hull_instance_id == std.math.maxInt(u32)) return error.HullInstanceIdExhausted;
        try self.hull_instances.ensureUnusedCapacity(self.allocator(), 1);
        try self.hull_ownership_history.ensureUnusedCapacity(self.allocator(), 1);
        var instance: hull_instance_mod.HullInstance = .{
            .id = @enumFromInt(self.next_hull_instance_id),
            .base_key = u.chassis_key,
            .status = .active,
            .intro_year = design.intro_year,
            .owner = owner,
        };
        for (u.slots.items) |slot| try instance.loadout.append(self.allocator(), .{ .part_key = slot.part_key });
        return .{
            .instance = instance,
            .history = .{
                .hull_instance_id = instance.id,
                .from_day = self.clock.day_index,
                .acquisition_type = .purchase,
                .prior_owner_key = try self.allocator().dupe(u8, prior_owner_key),
            },
        };
    }

    /// Commit a prepared new hull acquisition without allocation and return its identity.
    pub fn commitHullAcquisition(self: *GameState, u: *unit_mod.Unit, prepared: PreparedHullAcquisition) types.HullInstanceId {
        self.hull_instances.putAssumeCapacity(prepared.instance.id, prepared.instance);
        u.hull_instance_id = prepared.instance.id;
        self.hull_ownership_history.appendAssumeCapacity(prepared.history);
        self.next_hull_instance_id += 1;
        return prepared.instance.id;
    }

    /// The one writer for a salvage hull transfer (rule 20/3): change the existing
    /// hull's owner and status to `.active`, close any open ownership interval,
    /// and open a new `.salvage` interval naming the prior owner. `prior_owner_key`
    /// is duped into the campaign arena. Pool-path only — the hull instance must
    /// already exist. Used by both the player-salvage and employer-exchange paths.
    pub const PreparedHullTransfer = struct {
        hull: types.HullInstanceId,
        owner: hull_instance_mod.HullOwner,
        prior_owner_key: []const u8,
        reason: hull_instance_mod.AcquisitionType,
    };

    /// Own the provenance text and reserve history capacity for a hull transfer.
    pub fn prepareHullTransfer(self: *GameState, hid: types.HullInstanceId, new_owner: hull_instance_mod.HullOwner, prior_owner_key: []const u8, reason: hull_instance_mod.AcquisitionType) !PreparedHullTransfer {
        const owned_key = try self.allocator().dupe(u8, prior_owner_key);
        try self.hull_ownership_history.ensureUnusedCapacity(self.allocator(), 1);
        return .{ .hull = hid, .owner = new_owner, .prior_owner_key = owned_key, .reason = reason };
    }

    /// Commit a prepared hull transfer without allocation.
    pub fn commitHullTransfer(self: *GameState, prepared: PreparedHullTransfer) void {
        const inst = self.hull_instances.getPtr(prepared.hull).?;
        inst.owner = prepared.owner;
        inst.status = .active;
        for (self.hull_ownership_history.items) |*h| {
            if (h.hull_instance_id == prepared.hull and h.isOpen()) h.close(self.clock.day_index);
        }
        self.hull_ownership_history.appendAssumeCapacity(.{
            .hull_instance_id = prepared.hull,
            .from_day = self.clock.day_index,
            .to_day = null,
            .acquisition_type = prepared.reason,
            .prior_owner_key = prepared.prior_owner_key,
        });
    }

    pub fn transferHullOwnership(self: *GameState, hid: types.HullInstanceId, new_owner: hull_instance_mod.HullOwner, prior_owner_key: []const u8, reason: hull_instance_mod.AcquisitionType) !void {
        if (self.hull_instances.getPtr(hid) == null) return;
        const prepared = try self.prepareHullTransfer(hid, new_owner, prior_owner_key, reason);
        self.commitHullTransfer(prepared);
    }

    /// The one writer for returning an unsold market hull to its origin faction
    /// (rule 20/3): read the open ownership interval's `prior_owner_key` as the
    /// origin faction, set owner to `.{ .faction = key }`, open a new `.transfer`
    /// interval, and re-enter the hull into the faction's roster (rule 1, no
    /// partial truth: owner=.faction without a roster entry is forbidden).
    /// `prior_owner_key` is duped into the campaign arena.
    /// (docs/p3c-economy-design.md §2 "HullInstance ownership extension").
    pub fn returnMarketHullToFaction(self: *GameState, hid: types.HullInstanceId) !void {
        const prepared = (try self.prepareMarketHullReturn(hid)) orelse return;
        self.commitMarketHullReturn(prepared);
    }

    /// A market hull return prepared so its ownership history and origin roster
    /// can commit without allocation.
    pub const PreparedMarketHullReturn = struct {
        hull: types.HullInstanceId,
        origin_key: []const u8,
        existing_roster: bool,
    };

    /// Prepare a return of a market hull to its origin faction. Null means the
    /// hull no longer exists; preparation otherwise owns all required storage.
    pub fn prepareMarketHullReturn(self: *GameState, hid: types.HullInstanceId) !?PreparedMarketHullReturn {
        _ = self.hull_instances.getPtr(hid) orelse return null;
        var origin_key: []const u8 = "";
        for (self.hull_ownership_history.items) |h| {
            if (h.hull_instance_id == hid and h.isOpen()) origin_key = h.prior_owner_key;
        }
        const owned_key = try self.allocator().dupe(u8, origin_key);
        try self.hull_ownership_history.ensureUnusedCapacity(self.allocator(), 1);
        const existing_roster = self.faction_rosters.getPtr(origin_key) != null;
        if (existing_roster) {
            try self.faction_rosters.getPtr(origin_key).?.ensureUnusedCapacity(self.allocator(), 1);
        } else {
            try self.faction_rosters.ensureUnusedCapacity(self.allocator(), 1);
        }
        return .{ .hull = hid, .origin_key = owned_key, .existing_roster = existing_roster };
    }

    /// Return a prepared market hull to its origin faction without allocation.
    pub fn commitMarketHullReturn(self: *GameState, prepared: PreparedMarketHullReturn) void {
        const inst = self.hull_instances.getPtr(prepared.hull).?;
        inst.owner = .{ .faction = prepared.origin_key };
        for (self.hull_ownership_history.items) |*h| {
            if (h.hull_instance_id == prepared.hull and h.isOpen()) h.close(self.clock.day_index);
        }
        self.hull_ownership_history.appendAssumeCapacity(.{
            .hull_instance_id = prepared.hull,
            .from_day = self.clock.day_index,
            .to_day = null,
            .acquisition_type = .transfer,
            .prior_owner_key = prepared.origin_key,
        });
        if (!prepared.existing_roster) self.faction_rosters.putAssumeCapacity(prepared.origin_key, .empty);
        self.faction_rosters.getPtr(prepared.origin_key).?.appendAssumeCapacity(prepared.hull);
    }

    /// The one writer for discarding an unchosen pool-path wreck (rule 20/3):
    /// mark the hull permanently destroyed, set owner to `.destroyed`, and close
    /// any open ownership interval. Infallible — no allocation (terminal, no new
    /// ownership row). Called by `takeSalvage` after the chosen hulls are
    /// transferred, for every remaining pool-path candidate, and by
    /// `claimSpoils` for every destroyed drawn hull of a held field with no
    /// claim. The interval closes on `day`, the caller's operation day.
    pub fn finalizeDestroyedWreck(self: *GameState, hid: types.HullInstanceId, day: u32) void {
        const inst = self.hull_instances.getPtr(hid) orelse return;
        inst.status = .permanently_destroyed;
        inst.owner = .destroyed;
        // Close the open ownership interval in place (terminal; no new row).
        for (self.hull_ownership_history.items) |*h| {
            if (h.hull_instance_id == hid and h.isOpen()) h.close(day);
        }
    }

    /// The one writer for pre-campaign hull seeding (rule 20): link a HullInstance
    /// if the unit has none, open one `.initial` ownership interval, then append
    /// `inspections` scheduled-inspection entries (P3c.5). prior_owner_key is duped
    /// into the campaign arena. pre_campaign controls the instance flag and inspection
    /// seeding — callers pass `day_index == 0` as the gate.
    pub fn seedPreCampaignHull(self: *GameState, u: *unit_mod.Unit, prior_owner_key: []const u8, pre_campaign: bool, inspections: u8) !void {
        const alloc = self.allocator();
        if (u.hull_instance_id == .none) {
            _ = try self.linkNewHullInstance(u, pre_campaign);
        }
        const owned_key = try alloc.dupe(u8, prior_owner_key);
        try self.hull_ownership_history.append(alloc, .{
            .hull_instance_id = u.hull_instance_id,
            .from_day = self.clock.day_index,
            .to_day = null,
            .acquisition_type = .initial,
            .prior_owner_key = owned_key,
        });
        var i: u8 = 0;
        while (i < inspections) : (i += 1) {
            try self.maintenance_entries.append(alloc, .{
                .hull_instance_id = u.hull_instance_id,
                .day = self.clock.day_index,
                .tech = .none,
                .action = .inspection,
                .description = hull_instance_mod.MaintenanceAction.inspection.describe(),
                .battle_id = .none,
                .cost = 0,
            });
        }
    }

    /// Everything that points at a hull lets go of it. Shared by striking
    /// one off and by losing one to the enemy, so the two can never drift.
    pub fn detachUnit(self: *GameState, unit_id: types.UnitId) void {
        if (self.forces.getPtr(if (self.unit(unit_id)) |u| u.force else .none)) |f| {
            for (f.units.items, 0..) |id, i| if (id == unit_id) {
                _ = f.units.orderedRemove(i);
                break;
            };
        }
        var i: usize = 0;
        while (i < self.bay_jobs.items.len) {
            if (self.bay_jobs.items[i].unit == unit_id) _ = self.bay_jobs.orderedRemove(i) else i += 1;
        }
        i = 0;
        while (i < self.refit_plans.items.len) {
            if (self.refit_plans.items[i].unit == unit_id) _ = self.refit_plans.orderedRemove(i) else i += 1;
        }
        i = 0;
        while (i < self.unit_transfers.items.len) {
            if (self.unit_transfers.items[i].unit == unit_id) _ = self.unit_transfers.orderedRemove(i) else i += 1;
        }
    }

    // ------------------------------------------------------- golden master

    /// What happens to a field across a save (rule 45). Persisted: saved and
    /// restored exactly. Derived: rebuilt on load from persisted owners.
    /// Session: lives only while the campaign is open and cannot change an
    /// outcome. Scratch: never outlives the operation that fills it.
    pub const Persistence = enum { persisted, derived, session, scratch };

    /// Every `GameState` field and its persistence class: a field missing
    /// here, or a name that is no field, is a compile error. The golden
    /// master hashes the persisted and derived ones. Values derived inside a
    /// persisted owner (an HQ's staffing counts) are rebuilt by the loader,
    /// and the round-trip digest proves they come back the same.
    pub const field_persistence = [_]struct { []const u8, Persistence }{
        .{ "arena", .session }, // the memory the campaign lives in
        .{ "lifecycle_arena", .session }, // allocation ownership only
        .{ "faction_roster_lifecycle_arena", .session }, // allocation ownership only
        .{ "campaign_id", .session }, // the save store's row, not the campaign
        .{ "rng", .persisted },
        .{ "clock", .persisted },
        .{ "funds", .persisted },
        .{ "reputation", .persisted },
        .{ "outfit_name", .persisted },
        .{ "player_logo_key", .persisted },
        .{ "commander", .persisted },
        .{ "bankrupt", .persisted },
        .{ "auto_admit", .persisted },
        .{ "share_profit_bp", .persisted },
        .{ "ledger", .persisted },
        .{ "event_queue", .persisted },
        .{ "people", .persisted },
        .{ "units", .persisted },
        .{ "forces", .persisted },
        .{ "hqs", .persisted },
        .{ "retired_hqs", .persisted },
        .{ "contracts", .persisted },
        .{ "contract_offers", .persisted },
        .{ "market_listings", .persisted },
        .{ "loans", .persisted },
        .{ "spare_parts", .persisted },
        .{ "part_orders", .persisted },
        .{ "event_log", .persisted },
        .{ "next_battle_id", .persisted },
        .{ "battle_reports", .persisted },
        .{ "battles_in_progress", .persisted },
        .{ "held_hulls", .persisted },
        .{ "fund_couriers", .persisted },
        .{ "policies", .persisted },
        .{ "supply_policies", .persisted },
        .{ "stock_policies", .persisted },
        .{ "bay_jobs", .persisted },
        .{ "candidates", .persisted },
        .{ "hq_links", .persisted },
        .{ "unit_transfers", .persisted },
        .{ "faction_cooling", .persisted },
        .{ "faction_standing", .persisted },
        .{ "difficulty", .persisted },
        .{ "event_memory", .persisted },
        .{ "stats", .persisted },
        .{ "rating_history", .persisted },
        .{ "refit_plans", .persisted },
        .{ "next_person_id", .persisted },
        .{ "next_unit_id", .persisted },
        .{ "next_force_id", .persisted },
        .{ "next_hq_id", .persisted },
        .{ "next_contract_id", .persisted },
        .{ "next_listing_id", .persisted },
        .{ "next_candidate_id", .persisted },
        .{ "next_loan_id", .persisted },
        .{ "next_operation_id", .persisted },
        .{ "actors", .persisted },
        .{ "next_actor_id", .persisted },
        .{ "rivals", .persisted },
        .{ "next_rival_id", .persisted },
        .{ "merc_companies", .persisted },
        .{ "next_merc_company_id", .persisted },
        .{ "officer_arcs", .persisted },
        .{ "next_officer_arc_id", .persisted },
        .{ "hull_instances", .persisted },
        .{ "hull_combat_records", .persisted },
        .{ "maintenance_entries", .persisted },
        .{ "hull_ownership_history", .persisted },
        .{ "last_artillery_service_day", .persisted },
        .{ "artillery_formations", .persisted },
        .{ "artillery_offers", .persisted },
        .{ "next_artillery_formation_id", .persisted },
        .{ "next_artillery_offer_id", .persisted },
        .{ "next_hull_instance_id", .persisted },
        .{ "faction_rosters", .persisted },
        .{ "world_states", .persisted },
        .{ "personages", .persisted },
        .{ "personage_relations", .persisted },
        .{ "personage_standing", .persisted },
        .{ "intrigues", .persisted },
        .{ "next_intrigue_id", .persisted },
        .{ "next_personage_id", .persisted },
        .{ "conflicts", .persisted },
        .{ "next_conflict_id", .persisted },
        .{ "conflict_beats", .persisted },
        .{ "position_bids", .persisted },
        .{ "news_items", .persisted },
        .{ "next_news_id", .persisted },
    };

    pub fn persistenceOf(comptime name: []const u8) Persistence {
        inline for (field_persistence) |entry| if (comptime std.mem.eql(u8, entry[0], name)) return entry[1];
        @compileError("GameState." ++ name ++ " has no persistence class in field_persistence");
    }

    comptime {
        @setEvalBranchQuota(20_000);
        for (@typeInfo(GameState).@"struct".fields) |f| _ = persistenceOf(f.name);
        for (field_persistence) |entry| if (!@hasField(GameState, entry[0])) @compileError("field_persistence names no field: " ++ entry[0]);
    }
};

test "seat returns .none before any HQ, the only HQ when one exists, and the first HQ when several exist" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();

    // No HQs yet.
    try std.testing.expectEqual(types.HqId.none, gs.seat());

    // One HQ: seat returns its id.
    const id1: types.HqId = @enumFromInt(1);
    try gs.hqs.put(gs.allocator(), id1, .{ .id = id1, .name = "Home", .tier = .field, .planet_key = "galatea" });
    try std.testing.expectEqual(id1, gs.seat());

    // A second HQ: seat still returns the first (lowest insertion order).
    const id2: types.HqId = @enumFromInt(2);
    try gs.hqs.put(gs.allocator(), id2, .{ .id = id2, .name = "Far", .tier = .field, .planet_key = "galatea" });
    try std.testing.expectEqual(id1, gs.seat());
}

test "landsBy: a courier lands on its ETA; the watch the day before sees that landing" {
    const courier: FundCourier = .{ .to = .outfit, .amount = 1_000, .sent_day = 0, .eta_day = 5 };
    // Consumer: `tick.runTravel` credits the courier on the first day
    // `landsBy(today)` holds — its ETA, or any day after it.
    try std.testing.expect(!courier.landsBy(4));
    try std.testing.expect(courier.landsBy(5));
    try std.testing.expect(courier.landsBy(6));
    // Consumer: `checklist.watchDay` asks `landsBy(today + 1)` before the
    // tick, so it predicts the landing on the day before the ETA and no earlier.
    const watch_day: u32 = 4;
    try std.testing.expect(courier.landsBy(watch_day + 1) and !courier.landsBy(watch_day));
    try std.testing.expect(!courier.landsBy((watch_day - 1) + 1));
}

test "hiring assigns role-appropriate regular skills" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();

    const id = try gs.hirePerson("Grayson", "Carlyle", .mekwarrior);
    const p = gs.person(id).?;
    try std.testing.expectEqual(@as(?u8, 4), p.skill(.gunnery_mek));
    try std.testing.expectEqual(types.ExperienceLevel.regular, p.experience());
    try std.testing.expectEqual(@as(types.CBills, 1_500), p.monthlySalary());
}

test "postTransaction keeps funds and ledger in lockstep" {
    var gs = GameState.init(std.testing.allocator, .{ .start_funds = 1_000_000 });
    defer gs.deinit();

    try gs.postTransaction(.{ .day = 0, .amount = -300_000, .category = .unit_purchase });
    try std.testing.expectEqual(@as(types.CBills, 700_000), gs.funds);
    try std.testing.expectEqual(@as(types.CBills, -300_000), gs.ledger.balance());
}

test "addStock at a removed HQ returns UnknownSite" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();

    const missing: types.HqId = @enumFromInt(999);
    try std.testing.expectError(error.UnknownSite, gs.addStock(.{ .hq = missing }, "armor", 10));
}

test "addStock rejects a u32 overflow" {
    // A stock sum that would overflow u32 is a corrupt save (rule 47).
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    try gs.addStock(.outfit, "armor", std.math.maxInt(u32));
    try std.testing.expectError(error.StockOverflow, gs.addStock(.outfit, "armor", 1));
}

test "postTreasury against a removed HQ returns UnknownTreasury" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();

    const missing: types.HqId = @enumFromInt(999);
    try std.testing.expectError(error.UnknownTreasury, gs.postTreasury(.{ .hq = missing }, .{ .day = 0, .amount = 100, .category = .event }));
}

test "prepared treasury posting leaves ledger and balance unchanged on allocation failure" {
    var gs = GameState.init(std.testing.allocator, .{ .start_funds = 100 });
    defer gs.deinit();
    const funds_before = gs.funds;
    const entries_before = gs.ledger.transactions.items.len;
    const balance_before = gs.ledger.balance();
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;
    try std.testing.expectError(error.OutOfMemory, gs.prepareTreasuryPosting(.outfit, .{ .day = 0, .amount = 25, .category = .event }));
    try std.testing.expectEqual(funds_before, gs.funds);
    try std.testing.expectEqual(entries_before, gs.ledger.transactions.items.len);
    try std.testing.expectEqual(balance_before, gs.ledger.balance());

    var complete = GameState.init(std.testing.allocator, .{ .start_funds = 100 });
    defer complete.deinit();
    const prepared = try complete.prepareTreasuryPosting(.outfit, .{ .day = 0, .amount = 25, .category = .event });
    complete.commitTreasuryPosting(prepared);
    try std.testing.expectEqual(@as(types.CBills, 125), complete.funds);
    try std.testing.expectEqual(@as(types.CBills, 25), complete.ledger.balance());
}

test "prepared standing adjustment leaves a new key absent on allocation failure and updates existing keys" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const count_before = gs.faction_standing.count();
    gs.arena.state.used_list = null;
    gs.arena.state.free_list = null;
    gs.arena.child_allocator = std.testing.failing_allocator;
    try std.testing.expectError(error.OutOfMemory, gs.prepareStandingAdjustment("LC", 5));
    try std.testing.expectEqual(count_before, gs.faction_standing.count());
    try std.testing.expectEqual(@as(i32, 0), gs.standing("LC"));

    var complete = GameState.init(std.testing.allocator, .{});
    defer complete.deinit();
    const first = try complete.prepareStandingAdjustment("LC", 5);
    complete.commitStandingAdjustment(first);
    const existing = try complete.prepareStandingAdjustment("LC", 200);
    complete.commitStandingAdjustment(existing);
    try std.testing.expectEqual(@as(i32, 100), complete.standing("LC"));
}

test "recordHullAcquisition creates instance, opens interval, and closes prior on re-acquisition" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();

    // Unit with no hull instance yet.
    const uid = try gs.addUnit("WSP-1A");
    const u = gs.unit(uid).?;
    try std.testing.expectEqual(types.HullInstanceId.none, u.hull_instance_id);

    // First acquisition: instance created and linked, one open interval.
    gs.clock.day_index = 10;
    try gs.recordHullAcquisition(u, .purchase, "unknown");
    try std.testing.expect(u.hull_instance_id != .none);
    try std.testing.expectEqual(@as(usize, 1), gs.hull_ownership_history.items.len);
    const first = gs.hull_ownership_history.items[0];
    try std.testing.expectEqual(u.hull_instance_id, first.hull_instance_id);
    try std.testing.expectEqual(@as(u32, 10), first.from_day);
    try std.testing.expectEqual(@as(?u32, null), first.to_day);
    try std.testing.expectEqual(hull_instance_mod.AcquisitionType.purchase, first.acquisition_type);
    try std.testing.expectEqualStrings("unknown", first.prior_owner_key);

    // Second acquisition on same unit: prior interval closed, new open interval appended.
    gs.clock.day_index = 20;
    try gs.recordHullAcquisition(u, .salvage, "DC");
    try std.testing.expectEqual(@as(usize, 2), gs.hull_ownership_history.items.len);
    try std.testing.expectEqual(@as(?u32, 20), gs.hull_ownership_history.items[0].to_day); // closed
    const second = gs.hull_ownership_history.items[1];
    try std.testing.expectEqual(@as(u32, 20), second.from_day);
    try std.testing.expectEqual(@as(?u32, null), second.to_day); // open
    try std.testing.expectEqual(hull_instance_mod.AcquisitionType.salvage, second.acquisition_type);
    try std.testing.expectEqualStrings("DC", second.prior_owner_key);
}

test "day-zero ownership closure survives a later transfer" {
    var gs = GameState.init(std.testing.allocator, .{});
    defer gs.deinit();
    const uid = try gs.addUnit("WSP-1A");
    const u = gs.unit(uid).?;
    try gs.recordHullAcquisition(u, .purchase, "market");
    try gs.transferHullOwnership(u.hull_instance_id, .market, "player", .transfer);
    gs.clock.day_index = 1;
    try gs.transferHullOwnership(u.hull_instance_id, .player, "market", .salvage);
    try std.testing.expectEqual(@as(?u32, 0), gs.hull_ownership_history.items[0].to_day);
    try std.testing.expectEqual(@as(?u32, 1), gs.hull_ownership_history.items[1].to_day);
    try std.testing.expect(gs.hull_ownership_history.items[2].isOpen());
}
