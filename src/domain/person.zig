//! Personnel: roles, skills, salaries, status.
//! MekHQ counterpart: `personnel/Person.java`; salaries follow the CamOps
//! table (MekHQ default values) (docs/mekhq-map.md).

const std = @import("std");
const tuning = @import("tuning.zig").t;
const types = @import("types.zig");

pub const Role = enum {
    mekwarrior,
    vehicle_crew,
    aero_pilot,
    ba_trooper,
    infantry,
    tech_mek,
    tech_mechanic,
    tech_aero,
    tech_ba,
    astech,
    doctor,
    medic,
    admin_command,
    admin_logistics,
    admin_transport,
    admin_hr,
    admin_finance,
    dropship_crew,
    jumpship_crew,

    /// CamOps base monthly salary in C-bills (MekHQ defaults), before the
    /// experience multiplier.
    pub fn baseSalary(self: Role) types.CBills {
        return switch (self) {
            .mekwarrior, .aero_pilot => 1_500,
            .vehicle_crew => 900,
            .ba_trooper => 960,
            .infantry => 750,
            .tech_mek, .tech_aero, .tech_ba => 800,
            .tech_mechanic => 640,
            .astech => 400,
            .doctor => 1_500,
            .medic => 400,
            .admin_command, .admin_logistics, .admin_transport, .admin_hr, .admin_finance => 500,
            .dropship_crew, .jumpship_crew => 750,
        };
    }

    /// The piloting (or driving) skill a combat role handles its unit with,
    /// beside `primarySkill`'s gunnery; null for roles that crew no unit in
    /// the line. MekHQ keeps per-unit-type gunnery and piloting the same way.
    pub fn pilotingSkill(self: Role) ?types.SkillType {
        return switch (self) {
            .mekwarrior => .piloting_mek,
            .vehicle_crew => .driving_vee,
            .aero_pilot => .piloting_aero,
            else => null,
        };
    }

    /// The skill a role's competence is measured by.
    pub fn primarySkill(self: Role) types.SkillType {
        return switch (self) {
            .mekwarrior => .gunnery_mek,
            .vehicle_crew => .gunnery_vee,
            .aero_pilot => .gunnery_aero,
            .ba_trooper, .infantry => .small_arms,
            .tech_mek, .tech_ba => .tech_mek,
            .tech_mechanic => .tech_mechanic,
            .tech_aero => .tech_aero,
            .astech => .astech,
            .doctor => .doctor,
            .medic => .medtech,
            .admin_command, .admin_logistics, .admin_transport, .admin_hr, .admin_finance => .admin,
            .dropship_crew, .jumpship_crew => .piloting_aero,
        };
    }

    /// The skill slots a role is seeded with at hire time: a primary and an
    /// optional secondary. `dropship_crew` and `jumpship_crew` get no skills
    /// at hire even though `primarySkill()` returns `.piloting_aero` for them —
    /// that is a selection rule, not a seed rule (C11f write-path owner).
    pub const SkillSlots = struct { primary: ?types.SkillType, secondary: ?types.SkillType };
    pub fn skillSlots(self: Role) SkillSlots {
        return switch (self) {
            .mekwarrior => .{ .primary = .gunnery_mek, .secondary = .piloting_mek },
            .vehicle_crew => .{ .primary = .gunnery_vee, .secondary = .driving_vee },
            .aero_pilot => .{ .primary = .gunnery_aero, .secondary = .piloting_aero },
            .ba_trooper, .infantry => .{ .primary = .small_arms, .secondary = null },
            .tech_mek, .tech_ba => .{ .primary = .tech_mek, .secondary = null },
            .tech_mechanic => .{ .primary = .tech_mechanic, .secondary = null },
            .tech_aero => .{ .primary = .tech_aero, .secondary = null },
            .astech => .{ .primary = .astech, .secondary = null },
            .doctor => .{ .primary = .doctor, .secondary = null },
            .medic => .{ .primary = .medtech, .secondary = null },
            .admin_command, .admin_logistics, .admin_transport, .admin_hr, .admin_finance => .{ .primary = .admin, .secondary = null },
            .dropship_crew, .jumpship_crew => .{ .primary = null, .secondary = null },
        };
    }

    pub fn isAdmin(self: Role) bool {
        return switch (self) {
            .admin_command, .admin_logistics, .admin_transport, .admin_hr, .admin_finance => true,
            else => false,
        };
    }

    pub fn isCombat(self: Role) bool {
        return switch (self) {
            .mekwarrior, .vehicle_crew, .aero_pilot, .ba_trooper, .infantry => true,
            else => false,
        };
    }

    pub fn isTech(self: Role) bool {
        return switch (self) {
            .tech_mek, .tech_mechanic, .tech_aero, .tech_ba => true,
            else => false,
        };
    }

    /// Fills a hull's seat: its crew or its tech. The open-seat warning
    /// covers these; the manning warning covers the rest.
    pub fn fillsHullSeat(self: Role) bool {
        return switch (self) {
            .mekwarrior, .vehicle_crew, .aero_pilot, .tech_mek, .tech_mechanic, .tech_aero => true,
            else => false,
        };
    }

    /// The hiring hall keeps the combat floor for these: seat
    /// roles and the astech pool behind them.
    pub fn hallCombatFloor(self: Role) bool {
        return self.fillsHullSeat() or self == .astech;
    }
};

pub const Status = enum { active, wounded, mia, kia, retired, resigned, pow, released };

/// A seat's occupant today (`Person.seatState`).
pub const SeatState = enum { fit, recovering, away };

pub const InjuryLocation = enum { head, torso, left_arm, right_arm, left_leg, right_leg, internal };

/// One wound (MekHQ advanced medical `Injury`): where, how
/// bad (1 light … 3 crippling), when, and when a doctor expects it closed.
/// A permanent injury stays on the record after it heals and costs the
/// crew a point of skill (`permanentPenalty`).
pub const Injury = struct {
    location: InjuryLocation,
    severity: u8,
    incurred_day: u32,
    heal_done_day: ?u32 = null,
    doctor: types.PersonId = .none,
    permanent: bool = false,
    healed: bool = false,
};

pub const Person = struct {
    id: types.PersonId,
    first_name: []const u8,
    last_name: []const u8,
    callsign: ?[]const u8 = null,
    role: Role,
    secondary_role: ?Role = null,
    xp: u32 = 0,
    status: Status = .active,
    /// Skill levels keyed by SkillType; absent = untrained.
    skills: std.AutoHashMapUnmanaged(types.SkillType, u8) = .empty,
    fatigue: u8 = 0,
    morale: u8 = 50,
    recruited_day: u32 = 0,
    /// The day they left the outfit (retired, resigned, released); the
    /// posting they held stays on the record so the desk knows who walked.
    departed_day: ?u32 = null,
    salary_override: ?types.CBills = null,
    assigned_force: types.ForceId = .none,
    /// HQ staff posting (back office): admins here run the HQ.
    posted_hq: types.HqId = .none,
    /// Tech-time budget per week (techs only).
    weekly_hours: u16 = tuning.person.weekly_hours,
    /// Medbay: higher heals first when beds/doctors are short.
    medbay_priority: u8 = 0,
    /// R&R: unavailable until this day, fatigue decays double.
    leave_until_day: ?u32 = null,
    /// Set by the medical system once a doctor triages the wound: the day
    /// the last open injury closes (a cached copy of `healDoneDay`).
    wound_heal_day: ?u32 = null,
    /// Rank: set by seat and experience each payday unless pinned
    /// by `promote`. Scales pay through `monthlySalary`.
    rank: @import("rank.zig").Rank = .private,
    rank_pinned: bool = false,
    /// Service record: kill credits, battles fought, tours served,
    /// tours graded outstanding, and the awards earned (keys into
    /// data/tables/awards.zon).
    kills: u32 = 0,
    kill_bv: u32 = 0,
    battles: u32 = 0,
    tours: u32 = 0,
    outstanding_tours: u32 = 0,
    awards: std.ArrayListUnmanaged([]const u8) = .empty,
    /// Special abilities, keys into data/tables/abilities.zon; Edge
    /// is spent once per contract.
    abilities: std.ArrayListUnmanaged([]const u8) = .empty,
    edge_spent: bool = false,
    /// House of origin: set for prisoners of war, empty for your own.
    faction: []const u8 = "",
    /// Shares in contract profit (AtB shares): refreshed each payday
    /// from tenure, founding and rank; paid out pro rata at completion.
    shares: u8 = 0,
    /// Birthday as a day index relative to campaign start (negative for
    /// everyone born before it); null = unknown (legacy saves, bare hires).
    born_day: ?i32 = null,
    /// Loyalty timers: the last raise or bonus accepted, the last
    /// award pinned on.
    last_raise_day: ?u32 = null,
    last_award_day: ?u32 = null,
    /// Per-location injuries; open ones keep the person in
    /// the medbay, permanent ones stay on the record.
    injuries: std.ArrayListUnmanaged(Injury) = .empty,
    /// A wound only starts healing once the player admits them (the
    /// `admit` command) — untreated wounded block the turn.
    medbay_admitted: bool = false,
    /// In-progress training program (regional/brigade HQ only, ARCH §9.7).
    training: ?struct { skill: types.SkillType, done_day: u32 } = null,
    /// Whose books they are on (`types.Outfit`).
    outfit: types.Outfit = .player,

    pub fn deinit(self: *Person, alloc: std.mem.Allocator) void {
        self.skills.deinit(alloc);
        self.injuries.deinit(alloc);
        self.awards.deinit(alloc);
        self.abilities.deinit(alloc);
    }

    /// The player employs this person. The one player-scope test for people
    /// (rule 3; ARCHITECTURE.md §5 "Ownership"): every player rule, view and
    /// command walk of `GameState.people` skips a person it rejects.
    pub fn ownedByPlayer(self: *const Person) bool {
        return self.outfit == .player;
    }

    pub fn has(self: *const Person, ability_key: []const u8) bool {
        for (self.abilities.items) |a| if (std.mem.eql(u8, a, ability_key)) return true;
        return false;
    }

    pub fn hasAward(self: *const Person, key: []const u8) bool {
        for (self.awards.items) |a| if (std.mem.eql(u8, a, key)) return true;
        return false;
    }

    /// The counter an award checks.
    pub fn counter(self: *const Person, kind: @import("award.zig").Counter, day: u32) u32 {
        return switch (kind) {
            .kills => self.kills,
            .kill_bv => self.kill_bv,
            .battles => self.battles,
            .wounded => @intCast(self.injuries.items.len + @as(usize, @intFromBool(self.status == .wounded))),
            .tours => self.tours,
            .outstanding_tours => self.outstanding_tours,
            .service_years => self.tenureMonths(day) / types.months_per_year,
        };
    }

    /// Injuries still healing.
    pub fn openInjuries(self: *const Person) u32 {
        var n: u32 = 0;
        for (self.injuries.items) |i| if (!i.healed) {
            n += 1;
        };
        return n;
    }

    /// The day the last open injury closes (null: nothing triaged yet).
    pub fn healDoneDay(self: *const Person) ?u32 {
        var latest: ?u32 = null;
        for (self.injuries.items) |i| {
            if (i.healed) continue;
            const d = i.heal_done_day orelse continue;
            latest = @max(latest orelse 0, d);
        }
        return latest;
    }

    /// Lasting damage (MekHQ advanced medical modifiers, approximated):
    /// every permanent head or internal injury costs skill points in the
    /// cockpit (tuning.person.permanent_penalty_per_injury).
    pub fn permanentPenalty(self: *const Person) u8 {
        var n: u8 = 0;
        for (self.injuries.items) |i| {
            if (i.permanent and (i.location == .head or i.location == .internal)) n += tuning.person.permanent_penalty_per_injury;
        }
        return n;
    }

    /// Months on the payroll.
    pub fn tenureMonths(self: *const Person, day: u32) u32 {
        return (day -| self.recruited_day) / types.days_per_month;
    }

    /// Restless: low morale or deep fatigue — the flags the
    /// turnover roll counts. 0 = content.
    pub fn restlessness(self: *const Person) u8 {
        var n: u8 = 0;
        if (self.morale < tuning.person.restless_morale) n += 1;
        if (self.fatigue > tuning.person.exhausted_fatigue) n += 1;
        // A stake in the outfit keeps people at the table.
        return n -| (self.shares / tuning.person.shares_per_restless);
    }

    /// Age in years on `day`, if the birthday is known.
    pub fn ageYears(self: *const Person, day: u32) ?u32 {
        const born = self.born_day orelse return null;
        const days = @as(i64, day) - @as(i64, born);
        return if (days < 0) 0 else @intCast(@divTrunc(days, @as(i64, types.days_per_year)));
    }

    /// XP award scaled for youth: the young learn faster.
    pub fn xpGain(self: *const Person, day: u32, base: u32) u32 {
        const t = tuning.person;
        const age = self.ageYears(day) orelse return base;
        if (age >= t.age_young) return base;
        return @intCast(@divTrunc(@as(u64, base) * t.xp_young_bp + 9_999, 10_000));
    }

    /// Reasons to stay: which loyalty modifiers are in play today.
    pub fn loyalty(self: *const Person, day: u32) Loyalty {
        const t = tuning.person;
        return .{
            .founder = self.isFounder(),
            .veteran = self.tours >= t.veteran_tours,
            .recent_raise = if (self.last_raise_day) |d| day -| d < t.raise_loyalty_days else false,
            .recent_award = if (self.last_award_day) |d| day -| d < t.award_loyalty_days else false,
        };
    }

    /// On the books from day one: founders hold more shares and stand by
    /// the outfit.
    pub fn isFounder(self: *const Person) bool {
        return self.recruited_day == 0;
    }

    /// What this person's stake should be today.
    pub fn sharesDue(self: *const Person, day: u32) u8 {
        const t = tuning.person;
        if (!self.isOnBooks()) return 0;
        const eligible = self.role.isCombat() or self.role.isTech();
        if (!eligible) return 0;
        var n: u8 = 0;
        if (self.isFounder()) n = t.shares_founder else if (self.tenureMonths(day) >= t.shares_tenure_months) n = t.shares_base;
        if (n == 0) return 0;
        const rank_v = @intFromEnum(self.rank);
        const sgt = @intFromEnum(@import("rank.zig").Rank.sergeant);
        if (rank_v > sgt) n += rank_v - sgt;
        return n;
    }

    /// CamOps fatigue band: what tiredness costs in the cockpit.
    pub fn fatigueBand(self: *const Person) FatigueBand {
        return fatigueBandOf(self.fatigue);
    }

    /// The band a fatigue value falls in (for averages and columns).
    pub fn fatigueBandOf(fatigue: u32) FatigueBand {
        const t = tuning.person;
        if (fatigue >= t.fatigue_spent) return .spent;
        if (fatigue >= t.exhausted_fatigue) return .exhausted;
        if (fatigue >= t.fatigue_tired) return .tired;
        return .fresh;
    }

    /// Points added to gunnery and piloting targets by fatigue.
    pub fn fatiguePenalty(self: *const Person) u8 {
        return self.fatigueBand().penalty();
    }

    /// Spent: unfit for a seat while anyone fresher is free.
    pub fn isUnfit(self: *const Person) bool {
        return self.fatigueBand() == .spent;
    }

    /// Move morale by `delta`, clamped to 0…100. Cool Under Fire
    /// halves every loss; that rule lives here and nowhere else.
    pub fn addMorale(self: *Person, delta: i32) void {
        const d = if (delta < 0 and self.has("cool_under_fire")) @divTrunc(delta, 2) else delta;
        self.morale = @intCast(std.math.clamp(@as(i32, self.morale) + d, 0, 100));
    }

    /// Move fatigue by `delta`, clamped to 0…`max_fatigue`.
    pub fn addFatigue(self: *Person, delta: i32) void {
        self.fatigue = @intCast(std.math.clamp(@as(i32, self.fatigue) + delta, 0, @as(i32, max_fatigue)));
    }

    /// On the payroll and in the outfit's care: active or wounded. MIA,
    /// prisoners and everyone who left are off the books.
    pub fn isOnBooks(self: *const Person) bool {
        return self.status == .active or self.status == .wounded;
    }

    /// Left the outfit for good: dead, retired, resigned or released.
    pub fn isGone(self: *const Person) bool {
        return switch (self.status) {
            .kia, .retired, .resigned, .released => true,
            else => false,
        };
    }

    pub fn isAvailable(self: *const Person, day: u32) bool {
        if (self.status != .active) return false;
        if (self.leave_until_day) |until| if (day < until) return false;
        return true;
    }

    /// Whether a seated person takes their seat today: fit, recovering
    /// (wounded or on leave; the seat waits for them and the hull sits
    /// out), or away (missing, captured or gone; the seat is open).
    pub fn seatState(self: *const Person, day: u32) SeatState {
        if (self.isAvailable(day)) return .fit;
        return switch (self.status) {
            .wounded, .active => .recovering,
            else => .away,
        };
    }

    /// The day a recovering person is back: the triaged wound's discharge
    /// or the end of leave (null: not triaged yet, or not recovering).
    pub fn backDay(self: *const Person, day: u32) ?u32 {
        if (self.status == .wounded) return self.wound_heal_day;
        if (self.leave_until_day) |until| if (day < until) return until;
        return null;
    }

    pub fn skill(self: *const Person, s: types.SkillType) ?u8 {
        return self.skills.get(s);
    }

    /// Combat crews rate on gunnery+piloting; support roles on their primary
    /// skill counted twice (so level 4 ⇒ Regular, 3 ⇒ Veteran, matching the
    /// combat convention).
    pub fn experience(self: *const Person) types.ExperienceLevel {
        return switch (self.role) {
            .mekwarrior, .vehicle_crew, .aero_pilot => .fromCombatSkills(self.skill(self.role.primarySkill()) orelse 7, self.skill(self.role.pilotingSkill().?) orelse 8),
            .ba_trooper, .infantry => fromSupportSkill(self.skill(.small_arms)),
            .tech_mek, .tech_ba => fromSupportSkill(self.skill(.tech_mek)),
            .tech_mechanic => fromSupportSkill(self.skill(.tech_mechanic)),
            .tech_aero => fromSupportSkill(self.skill(.tech_aero)),
            .astech => fromSupportSkill(self.skill(.astech)),
            .doctor => fromSupportSkill(self.skill(.doctor)),
            .medic => fromSupportSkill(self.skill(.medtech)),
            .admin_command, .admin_logistics, .admin_transport, .admin_hr, .admin_finance => fromSupportSkill(self.skill(.admin)),
            .dropship_crew, .jumpship_crew => .regular,
        };
    }

    fn fromSupportSkill(level: ?u8) types.ExperienceLevel {
        const l = level orelse 7;
        return types.ExperienceLevel.fromCombatSkills(l, l);
    }

    /// Monthly salary: CamOps base × experience multiplier, unless overridden.
    pub fn monthlySalary(self: *const Person) types.CBills {
        if (self.salary_override) |s| return s;
        return types.applyBp(types.applyBp(self.role.baseSalary(), self.experience().salaryMultBp()), self.rank.payBp());
    }

    /// What the outfit owes when this person leaves: a month's
    /// pay per full year served, capped. Under a year: nothing.
    pub fn severance(self: *const Person, day: u32) types.CBills {
        const t = tuning.person;
        const years = self.tenureMonths(day) / types.months_per_year;
        const months = @min(years * t.severance_months_per_year, t.severance_cap_months);
        const full = self.monthlySalary() * @as(types.CBills, months);
        // Shareholders already hold a stake: half the payout.
        return if (self.shares > 0) @divTrunc(full, 2) else full;
    }

    /// "Sgt. Lori Kalmar" for rosters and AARs.
    pub fn rankedName(self: *const Person, alloc: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{s} {s} {s}", .{ self.rank.abbrev(), self.first_name, self.last_name });
    }

    /// Birthday from an age on a given day: recruitment and the
    /// save migration that back-fills older people both use it.
    pub fn setBirthdayFromAge(self: *Person, day: u32, age: u32) void {
        self.born_day = @as(i32, @intCast(day)) - @as(i32, @intCast(age)) * @as(i32, types.days_per_year);
    }

    /// "Lori Kalmar": the name without the rank, for rosters and log lines.
    pub fn fullName(self: *const Person, alloc: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(alloc, "{s} {s}", .{ self.first_name, self.last_name });
    }

    /// "Sgt Kalmar": rank and surname, for tight columns.
    pub fn shortName(self: *const Person, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s} {s}", .{ self.rank.abbrev(), self.last_name }) catch self.last_name;
    }
};

// ------------------------------------------------------------ xp progression
// XP is earned anywhere (monthly service, scenarios, tech work); spending it
// to improve a skill happens only through a training program at a regional/
// brigade HQ (ARCH §9.7). The machinery lives here.

/// XP cost to improve a skill TO `new_level` (lower level = better, combat
/// convention). Costs double per step toward mastery.
pub fn improveCost(new_level: u8) u32 {
    if (new_level >= 5) return tuning.person.improve_cost_base / 2;
    return tuning.person.improve_cost_base << @intCast(4 - new_level);
}

pub const TrainError = error{ NotTrained, InsufficientXp, AlreadyMastered };

/// Spend XP to improve an existing skill by one step. The training system
/// calls this after validating HQ + program time.
pub fn spendXpToImprove(p: *Person, skill_type: types.SkillType) TrainError!void {
    const current = p.skill(skill_type) orelse return TrainError.NotTrained;
    if (current == 0) return TrainError.AlreadyMastered;
    const cost = improveCost(current - 1);
    if (p.xp < cost) return TrainError.InsufficientXp;
    p.xp -= cost;
    p.skills.putAssumeCapacity(skill_type, current - 1);
}

test "a wounded or resting pilot keeps the seat; a missing one leaves it open" {
    var p: Person = .{ .id = @enumFromInt(1), .first_name = "A", .last_name = "B", .role = .mekwarrior };
    try std.testing.expectEqual(SeatState.fit, p.seatState(10));
    p.leave_until_day = 14;
    try std.testing.expectEqual(SeatState.recovering, p.seatState(10));
    try std.testing.expectEqual(@as(?u32, 14), p.backDay(10));
    try std.testing.expectEqual(SeatState.fit, p.seatState(14));
    p.leave_until_day = null;
    p.status = .wounded;
    try std.testing.expectEqual(SeatState.recovering, p.seatState(10));
    try std.testing.expectEqual(@as(?u32, null), p.backDay(10));
    p.wound_heal_day = 30;
    try std.testing.expectEqual(@as(?u32, 30), p.backDay(10));
    p.status = .mia;
    try std.testing.expectEqual(SeatState.away, p.seatState(10));
}

test "xp costs double toward mastery" {
    try std.testing.expectEqual(@as(u32, 4), improveCost(5));
    try std.testing.expectEqual(@as(u32, 8), improveCost(4));
    try std.testing.expectEqual(@as(u32, 16), improveCost(3));
    try std.testing.expectEqual(@as(u32, 32), improveCost(2));
    try std.testing.expectEqual(@as(u32, 128), improveCost(0));
}

test "spending xp improves a skill and drains the pool" {
    var p: Person = .{ .id = @enumFromInt(1), .first_name = "Kai", .last_name = "Allard", .role = .mekwarrior };
    defer p.deinit(std.testing.allocator);
    try p.skills.put(std.testing.allocator, .gunnery_mek, 4);
    p.xp = 20;

    try std.testing.expectError(TrainError.NotTrained, spendXpToImprove(&p, .piloting_mek));
    try std.testing.expectError(TrainError.NotTrained, spendXpToImprove(&p, .doctor));

    try spendXpToImprove(&p, .gunnery_mek); // 4 → 3 costs 16
    try std.testing.expectEqual(@as(?u8, 3), p.skill(.gunnery_mek));
    try std.testing.expectEqual(@as(u32, 4), p.xp);
    try std.testing.expectError(TrainError.InsufficientXp, spendXpToImprove(&p, .gunnery_mek));
}

// ------------------------------------------------------- fatigue (ARCH §9.7)
// Fatigue accrues when a contract ends without rotating through a regional
// HQ, never decays in the field, and decays weekly at a regional HQ. It caps
// at 100: degraded, never spiraling. Applied to every person attached to the
// deploying company.

pub const max_fatigue = tuning.person.max_fatigue;

/// The loyalty modifiers; `count()` is how many restless flags
/// they cancel on the payday roll.
pub const Loyalty = struct {
    founder: bool = false,
    veteran: bool = false,
    recent_raise: bool = false,
    recent_award: bool = false,

    pub fn count(self: Loyalty) u8 {
        return @as(u8, @intFromBool(self.founder)) + @intFromBool(self.veteran) + @intFromBool(self.recent_raise) + @intFromBool(self.recent_award);
    }

    /// "founder, veteran (tours), recent raise" for logs and the record.
    pub fn text(self: Loyalty, alloc: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        const parts = [_]struct { bool, []const u8 }{ .{ self.founder, "founder" }, .{ self.veteran, "veteran" }, .{ self.recent_raise, "recent raise" }, .{ self.recent_award, "recent award" } };
        for (parts) |pt| if (pt[0]) {
            if (out.items.len > 0) try out.appendSlice(alloc, ", ");
            try out.appendSlice(alloc, pt[1]);
        };
        return out.toOwnedSlice(alloc);
    }
};

test "loyalty modifiers count and name themselves" {
    const t = tuning.person;
    var p: Person = .{ .id = @enumFromInt(1), .first_name = "A", .last_name = "B", .role = .mekwarrior, .recruited_day = 10 };
    try std.testing.expectEqual(@as(u8, 0), p.loyalty(1000).count());
    p.tours = t.veteran_tours;
    p.last_raise_day = 900;
    try std.testing.expectEqual(@as(u8, 2), p.loyalty(1000).count());
    try std.testing.expect(!p.loyalty(900 + t.raise_loyalty_days).recent_raise);
    p.recruited_day = 0;
    p.last_award_day = 990;
    const l = p.loyalty(1000);
    try std.testing.expectEqual(@as(u8, 4), l.count());
    const txt = try l.text(std.testing.allocator);
    defer std.testing.allocator.free(txt);
    try std.testing.expectEqualStrings("founder, veteran, recent raise, recent award", txt);
}

/// CamOps fatigue bands. MekHQ counterpart: `Fatigue` option thresholds.
pub const FatigueBand = enum {
    fresh,
    tired,
    exhausted,
    spent,

    pub fn penalty(self: FatigueBand) u8 {
        return switch (self) {
            .fresh => 0,
            .tired => 1,
            .exhausted => 2,
            .spent => 3,
        };
    }
};

test "shares from tenure, founding and rank; they calm restlessness and halve severance" {
    const t = tuning.person;
    var p: Person = .{ .id = @enumFromInt(1), .first_name = "A", .last_name = "B", .role = .mekwarrior, .recruited_day = 100 };
    try std.testing.expectEqual(@as(u8, 0), p.sharesDue(200)); // under a year, no stake
    try std.testing.expectEqual(t.shares_base, p.sharesDue(100 + t.shares_tenure_months * 30));
    p.rank = .lieutenant; // two above sergeant
    try std.testing.expectEqual(t.shares_base + 2, p.sharesDue(100 + t.shares_tenure_months * 30));
    var f: Person = .{ .id = @enumFromInt(2), .first_name = "F", .last_name = "O", .role = .tech_mek, .recruited_day = 0 };
    try std.testing.expectEqual(t.shares_founder, f.sharesDue(10));
    var clerk: Person = .{ .id = @enumFromInt(3), .first_name = "C", .last_name = "K", .role = .admin_hr, .recruited_day = 0 };
    try std.testing.expectEqual(@as(u8, 0), clerk.sharesDue(1000));
    // Three shares cancel one restless flag; a stake halves severance.
    f.morale = 0;
    f.fatigue = 100;
    try std.testing.expectEqual(@as(u8, 2), f.restlessness());
    f.shares = t.shares_per_restless;
    try std.testing.expectEqual(@as(u8, 1), f.restlessness());
    const day = 24 * 30;
    const without = f.monthlySalary() * 2;
    try std.testing.expectEqual(@divTrunc(without, 2), f.severance(day));
    f.shares = 0;
    try std.testing.expectEqual(without, f.severance(day));
}

test "age from the birthday; the young learn faster" {
    var p: Person = .{ .id = @enumFromInt(1), .first_name = "A", .last_name = "B", .role = .mekwarrior };
    try std.testing.expect(p.ageYears(100) == null);
    try std.testing.expectEqual(@as(u32, 3), p.xpGain(100, 3)); // unknown age: unchanged
    p.born_day = -20 * 365;
    try std.testing.expectEqual(@as(u32, 20), p.ageYears(0).?);
    try std.testing.expectEqual(@as(u32, 21), p.ageYears(365).?);
    try std.testing.expectEqual(@as(u32, 4), p.xpGain(0, 3)); // 3 × 1.2 rounded up
    p.born_day = -40 * 365;
    try std.testing.expectEqual(@as(u32, 3), p.xpGain(0, 3));
}

test "fatigue bands and their penalties" {
    var p: Person = .{ .id = @enumFromInt(1), .first_name = "A", .last_name = "B", .role = .mekwarrior };
    p.fatigue = 0;
    try std.testing.expectEqual(FatigueBand.fresh, p.fatigueBand());
    p.fatigue = tuning.person.fatigue_tired;
    try std.testing.expectEqual(@as(u8, 1), p.fatiguePenalty());
    p.fatigue = tuning.person.exhausted_fatigue;
    try std.testing.expectEqual(@as(u8, 2), p.fatiguePenalty());
    p.fatigue = tuning.person.fatigue_spent;
    try std.testing.expectEqual(@as(u8, 3), p.fatiguePenalty());
    try std.testing.expect(p.isUnfit());
}

/// Fatigue gained at the end of a contract, scaled by how long it ran and
/// how hard it fought: a quiet garrison wears lightly, a bloody raid
/// campaign wears hard.
pub fn contractFatigueGain(length_months: u8, battles_fought: u8, casualties_pct: u8) u8 {
    return contractFatigueGainFor(length_months, battles_fought, casualties_pct, false);
}

/// Garrison-class tours wear a third as much per month: barracks,
/// hot food and a town, not a laager.
pub fn contractFatigueGainFor(length_months: u8, battles_fought: u8, casualties_pct: u8, garrison: bool) u8 {
    const months: u32 = if (garrison) @as(u32, length_months) / tuning.person.garrison_tour_months_divisor else length_months;
    const gain: u32 = months +
        @as(u32, battles_fought) * tuning.person.fatigue_per_battle +
        @as(u32, casualties_pct) / tuning.person.fatigue_casualty_divisor;
    return @intCast(@min(gain, tuning.person.fatigue_contract_cap));
}

/// Weekly fatigue recovery at a regional/brigade HQ; a better mess means
/// better R&R. In the field: zero.
pub fn fatigueDecayPerWeek(mess_level: u8) u8 {
    return tuning.person.fatigue_decay_base + tuning.person.fatigue_decay_per_mess * mess_level;
}

pub fn applyFatigue(current: u8, gain: u8) u8 {
    return @min(max_fatigue, @as(u32, current) + gain);
}

test "quiet garrisons wear lightly, bloody campaigns wear hard" {
    const garrison = contractFatigueGain(18, 1, 2); // long but quiet
    const raid = contractFatigueGain(3, 8, 25); // short and vicious
    try std.testing.expect(raid > garrison);
    try std.testing.expectEqual(@as(u8, 50), contractFatigueGain(24, 20, 100)); // capped per contract
    try std.testing.expectEqual(@as(u8, max_fatigue), applyFatigue(90, 40)); // capped overall
}

test "a long quiet garrison banks a third of a combat tour's fatigue" {
    try std.testing.expect(contractFatigueGainFor(24, 0, 0, true) < contractFatigueGainFor(24, 0, 0, false));
    try std.testing.expectEqual(@as(u8, 8), contractFatigueGainFor(24, 0, 0, true));
}

test "the mess hall earns its keep at home" {
    try std.testing.expect(fatigueDecayPerWeek(3) > fatigueDecayPerWeek(0));
}

// ---------------------------------------- skill → 2d6 roll bonus (ARCH §7)
// MekHQ skill convention: lower value = more skilled (0 elite, 7 untrained).
// The 2d6 modifier is `skill_roll_base − skill`, so an elite pilot adds +5
// and an untrained hand adds −2 (MekHQ `SkillType.finalSkillValue`, rule 60).

/// Baseline for the skill → 2d6 roll-bonus formula (MekHQ rule 60, CamOps
/// skill system): `skill_roll_base − skill` maps 0 (elite) → +5, 5 (untrained
/// entry) → 0. Every consumer calls this; the constant appears once.
pub const skill_roll_base: i32 = 5;

/// Roll bonus for a person's skill level (lower skill = better, combat
/// convention). Returns `skill_roll_base − skill`. Pure and allocation-free.
pub fn skillRollBonus(skill: u8) i32 {
    return skill_roll_base - @as(i32, skill);
}

test "skillRollBonus: elite → +5, untrained → −2; agrees with inverse" {
    try std.testing.expectEqual(@as(i32, 5), skillRollBonus(0));
    try std.testing.expectEqual(@as(i32, 4), skillRollBonus(1));
    try std.testing.expectEqual(@as(i32, 0), skillRollBonus(5));
    try std.testing.expectEqual(@as(i32, -2), skillRollBonus(7)); // 7 = true untrained (no skill)
    // Monotone: better skill → higher bonus.
    try std.testing.expect(skillRollBonus(2) > skillRollBonus(3));
    // The owner's formula: skill_roll_base − skill, every skill level.
    for (0..8) |s| {
        const expected: i32 = skill_roll_base - @as(i32, @intCast(s));
        try std.testing.expectEqual(expected, skillRollBonus(@intCast(s)));
    }
}

test "salary follows CamOps table with experience multiplier" {
    var p: Person = .{ .id = @enumFromInt(1), .first_name = "Natasha", .last_name = "K", .role = .mekwarrior };
    defer p.deinit(std.testing.allocator);
    try p.skills.put(std.testing.allocator, .gunnery_mek, 2);
    try p.skills.put(std.testing.allocator, .piloting_mek, 3);
    try std.testing.expectEqual(types.ExperienceLevel.elite, p.experience());
    try std.testing.expectEqual(@as(types.CBills, 4_800), p.monthlySalary()); // 1500 × 3.2
}

test "injuries: open ones set the discharge day, permanent head wounds cost skill" {
    var p: Person = .{ .id = @enumFromInt(1), .first_name = "A", .last_name = "B", .role = .mekwarrior };
    defer p.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?u32, null), p.healDoneDay());
    try p.injuries.append(std.testing.allocator, .{ .location = .left_leg, .severity = 1, .incurred_day = 0, .heal_done_day = 12 });
    try p.injuries.append(std.testing.allocator, .{ .location = .head, .severity = 3, .incurred_day = 0, .heal_done_day = 30, .permanent = true });
    try std.testing.expectEqual(@as(u32, 2), p.openInjuries());
    try std.testing.expectEqual(@as(?u32, 30), p.healDoneDay());
    p.injuries.items[1].healed = true;
    try std.testing.expectEqual(@as(?u32, 12), p.healDoneDay());
    try std.testing.expectEqual(@as(u8, 1), p.permanentPenalty());
}

test "morale and fatigue move through one clamp; Cool Under Fire halves a loss" {
    var p: Person = .{ .id = @enumFromInt(1), .first_name = "A", .last_name = "B", .role = .mekwarrior };
    defer p.deinit(std.testing.allocator);
    p.addMorale(-60);
    try std.testing.expectEqual(@as(u8, 0), p.morale);
    p.addMorale(150);
    try std.testing.expectEqual(@as(u8, 100), p.morale);
    p.addFatigue(-5);
    try std.testing.expectEqual(@as(u8, 0), p.fatigue);
    p.addFatigue(500);
    try std.testing.expectEqual(max_fatigue, p.fatigue);
    try p.abilities.append(std.testing.allocator, "cool_under_fire");
    p.morale = 50;
    p.addMorale(-10);
    try std.testing.expectEqual(@as(u8, 45), p.morale);
    p.addMorale(-1); // a one-point grind rounds to nothing
    try std.testing.expectEqual(@as(u8, 45), p.morale);
}

test "names come from one family of helpers" {
    var p: Person = .{ .id = @enumFromInt(1), .first_name = "Lori", .last_name = "Kalmar", .role = .mekwarrior };
    defer p.deinit(std.testing.allocator);
    const full = try p.fullName(std.testing.allocator);
    defer std.testing.allocator.free(full);
    try std.testing.expectEqualStrings("Lori Kalmar", full);
    var buf: [48]u8 = undefined;
    const short = p.shortName(&buf);
    try std.testing.expect(std.mem.endsWith(u8, short, " Kalmar"));
}

test "baseSalary owns the CamOps base; monthlySalary composes it with experience and rank" {
    // Consumer: monthlySalary = applyBp(applyBp(role.baseSalary(), experience.salaryMultBp()), rank.payBp()).
    // Verify representative roles against the CamOps table.
    try std.testing.expectEqual(@as(types.CBills, 1_500), Role.mekwarrior.baseSalary());
    try std.testing.expectEqual(@as(types.CBills, 1_500), Role.aero_pilot.baseSalary());
    try std.testing.expectEqual(@as(types.CBills, 900), Role.vehicle_crew.baseSalary());
    try std.testing.expectEqual(@as(types.CBills, 400), Role.astech.baseSalary());
    // Regular mekwarrior at private rank (pay_bp=10_000): 1500 × 1.0 × 1.0 = 1500.
    var reg: Person = .{ .id = @enumFromInt(20), .first_name = "A", .last_name = "B", .role = .mekwarrior };
    defer reg.deinit(std.testing.allocator);
    try reg.skills.put(std.testing.allocator, .gunnery_mek, 4);
    try reg.skills.put(std.testing.allocator, .piloting_mek, 5);
    try std.testing.expectEqual(types.ExperienceLevel.regular, reg.experience());
    try std.testing.expectEqual(@as(types.CBills, 1_500), reg.monthlySalary());
    // Veteran mekwarrior at private rank: 1500 × 1.6 = 2400.
    var vet: Person = .{ .id = @enumFromInt(21), .first_name = "C", .last_name = "D", .role = .mekwarrior };
    defer vet.deinit(std.testing.allocator);
    try vet.skills.put(std.testing.allocator, .gunnery_mek, 3);
    try vet.skills.put(std.testing.allocator, .piloting_mek, 4);
    try std.testing.expectEqual(types.ExperienceLevel.veteran, vet.experience());
    try std.testing.expectEqual(@as(types.CBills, 2_400), vet.monthlySalary());
}
