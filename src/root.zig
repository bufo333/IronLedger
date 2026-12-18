//! Module root for the simulation core and its SQLite persistence. See
//! ARCHITECTURE.md. The core (domain, sim, econ, gen) is pure and
//! deterministic: no I/O, no wall clock, no globals.
//! No MekHQ counterpart: the module root (docs/mekhq-map.md).

const std = @import("std");

// domain/ — entities
pub const types = @import("domain/types.zig");
pub const person = @import("domain/person.zig");
pub const unit = @import("domain/unit.zig");
pub const chassis = @import("domain/chassis.zig");
pub const tuning = @import("domain/tuning.zig");
pub const difficulty = @import("domain/difficulty.zig");
pub const rank = @import("domain/rank.zig");
pub const award = @import("domain/award.zig");
pub const ability = @import("domain/ability.zig");
pub const rat = @import("domain/rat.zig");
pub const faction = @import("domain/faction.zig");
pub const scenario = @import("domain/scenario.zig");
pub const opfor = @import("domain/opfor.zig");
pub const skulls = @import("domain/skulls.zig");
pub const artillery_calculators = @import("domain/artillery_calculators.zig");
pub const artillery_operation_rules = @import("domain/artillery_operations.zig");
pub const artillery_formation = @import("domain/artillery_formation.zig");
pub const artillery_crew = @import("sim/artillery_crew.zig");
pub const artillery_service = @import("sim/artillery_service.zig");
pub const artillery_operations = @import("sim/artillery_operations.zig");
pub const artillery = @import("sim/artillery.zig");
pub const artillery_battle = @import("sim/artillery_battle.zig");
pub const artillery_combat = @import("domain/artillery_combat.zig");
pub const battle_preparation = @import("sim/battle_preparation.zig");
pub const battle_prepared_storage = @import("sim/battle_prepared_storage.zig");
pub const battle_casualties = @import("sim/battle_casualties.zig");
pub const battle_recovery = @import("sim/battle_recovery.zig");
pub const battle_phases = @import("sim/battle_phases.zig");
pub const battle_phase = @import("domain/battle_phase.zig");
pub const artillery_store = @import("persist/artillery_store.zig");
pub const artillery_battle_store = @import("persist/artillery_battle_store.zig");
pub const artillery_catalogue = @import("domain/artillery_catalogue.zig");
pub const terrain = @import("domain/terrain.zig");
/// Build-time facts: the data directory overlaid with `-Ddata=`,
/// and which files it replaced. Constants, not state.
pub const build_info = @import("build_options");

/// "stock tables" or "mod <dir>: 3 files (chassis.zon, …)" for settings
/// screens and banners.
pub fn dataProvenance(alloc: std.mem.Allocator) ![]const u8 {
    if (build_info.data_dir) |dir| {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "mod {s}: {d} file{s} overlaid", .{ dir, build_info.data_overlays.len, if (build_info.data_overlays.len == 1) "" else "s" }));
        for (build_info.data_overlays, 0..) |f, i| try out.appendSlice(alloc, try std.fmt.allocPrint(alloc, "{s}{s}", .{ if (i == 0) " (" else ", ", f }));
        if (build_info.data_overlays.len > 0) try out.append(alloc, ')');
        return out.toOwnedSlice(alloc);
    }
    return "stock tables (data/)";
}
pub const personnel = @import("sim/personnel.zig");
pub const planet = @import("domain/planet.zig");
pub const meklab = @import("domain/meklab.zig");
pub const commander = @import("domain/commander.zig");
pub const part = @import("domain/part.zig");
pub const force = @import("domain/force.zig");
pub const contract = @import("domain/contract.zig");
pub const hq = @import("domain/hq.zig");
pub const events = @import("domain/events.zig");
pub const autoresolve = @import("domain/autoresolve.zig");
pub const battle_report = @import("domain/battle_report.zig");
pub const hq_link = @import("domain/hq_link.zig");
pub const arc = @import("domain/arc.zig");
pub const operation = @import("domain/operation.zig");
pub const actor = @import("domain/actor.zig");
pub const situation = @import("domain/situation.zig");
pub const rival = @import("domain/rival.zig");
pub const merc_company = @import("domain/merc_company.zig");
pub const merc_band = @import("domain/merc_band.zig");
pub const logo = @import("domain/logo.zig");
pub const officer = @import("domain/officer.zig");
pub const personage = @import("domain/personage.zig");
pub const personage_data = @import("domain/personage_data.zig");
pub const conflict = @import("domain/conflict.zig");
pub const political_event = @import("domain/political_event.zig");
pub const news_item = @import("domain/news.zig");

// sim/ — state, time, randomness, battle resolution
pub const state = @import("sim/state.zig");
pub const crew = @import("sim/crew.zig");
pub const tick = @import("sim/tick.zig");
pub const field_supply = @import("sim/field_supply.zig");
pub const maintenance = @import("sim/maintenance.zig");
pub const medical = @import("sim/medical.zig");
pub const hq_ops = @import("sim/hq_ops.zig");
pub const checklist = @import("sim/checklist.zig");
pub const network = @import("sim/network.zig");
pub const contract_control = @import("sim/contract_control.zig");
pub const operations = @import("sim/operations.zig");
pub const queries = @import("sim/queries.zig");
pub const campaign_scripts = @import("sim/campaign_scripts.zig");
pub const table = @import("sim/table.zig");
pub const black_market = @import("sim/black_market.zig");
pub const merc_lifecycle = @import("sim/merc_lifecycle.zig");
pub const merc_growth = @import("sim/merc_growth.zig");
pub const merc_contracts = @import("sim/merc_contracts.zig");
pub const competition = @import("sim/competition.zig");
pub const merc_identity = @import("sim/merc_identity.zig");
pub const personages = @import("sim/personages.zig");
pub const personage_relations = @import("sim/personage_relations.zig");
pub const politics = @import("sim/politics.zig");
pub const intrigue = @import("sim/intrigue.zig");
pub const news = @import("sim/news.zig");

// persist/ — SQLite save files
pub const sqlite = @import("persist/sqlite.zig");
pub const store = @import("persist/store.zig");
pub const lobby = @import("persist/lobby.zig");
pub const commands = @import("sim/commands.zig");
pub const cli = @import("sim/cli.zig");
pub const rng = @import("sim/rng.zig");
pub const digest = @import("sim/digest.zig");
pub const campaign_backup = @import("sim/campaign_backup.zig");
pub const clock = @import("domain/clock.zig");
pub const contract_events = @import("sim/contract_events.zig");
pub const situations = @import("sim/situations.zig");
pub const battle = @import("sim/battle.zig");
pub const after_action = @import("sim/after_action.zig");

// econ/ — money, markets, supply network
pub const finance = @import("econ/finance.zig");
pub const logistics = @import("econ/logistics.zig");
pub const market = @import("econ/market.zig");
pub const contract_market = @import("sim/contract_market.zig");
pub const conventional_market = @import("sim/conventional_market.zig");

// gen/ — procedural generation
pub const company_gen = @import("gen/company_gen.zig");
pub const roster_gen = @import("gen/roster_gen.zig");
pub const logo_name = @import("gen/logo_name.zig");
pub const starter_company = @import("sim/starter_company.zig");
pub const roster_seed = @import("sim/roster_seed.zig");
pub const person_gen = @import("gen/person_gen.zig");
pub const personage_gen = @import("gen/personage_gen.zig");

test {
    std.testing.refAllDecls(@This());
}

// A filtered test build (`zig build test-scoped`, docs/scoped-gate.py) finds
// the tests of a file only when it analyses that file. The exports above are
// analysed through refAllDecls; the files below hold tests but are reached
// only from function bodies, which a filtered build may skip. The commit gate
// adds this test to every game scope and fails when a test-bearing file is
// neither exported above nor imported here.
test "scoped gate: discover every game test file" {
    _ = @import("domain/hull_instance.zig");
    _ = @import("domain/world_state.zig");
    _ = @import("sim/actors.zig");
    _ = @import("sim/artillery_field.zig");
    _ = @import("sim/faction_surplus.zig");
    _ = @import("sim/founding.zig");
    _ = @import("sim/held_hulls.zig");
    _ = @import("sim/lift.zig");
    _ = @import("sim/offer_rating.zig");
    _ = @import("sim/officers.zig");
    _ = @import("sim/operation_control.zig");
    _ = @import("sim/posture.zig");
    _ = @import("sim/rating.zig");
    _ = @import("sim/readiness.zig");
    _ = @import("sim/refit.zig");
    _ = @import("sim/rivals.zig");
    _ = @import("sim/sites.zig");
    _ = @import("sim/toe.zig");
    _ = @import("sim/treasury.zig");
    _ = @import("sim/wcwidth.zig");
    _ = @import("sim/world_state.zig");
}
