//! CLI entry point (application layer). Scripted demo by default; pass
//! `--repl` (`zig build run -- --repl`) for an interactive command loop,
//! or `--tui` for the terminal client (Stage 12, src/tui/). The CLI stays
//! the scripting/debug interface.
//! No MekHQ counterpart: the scripted demo and the REPL (docs/mekhq-map.md).

test {
    _ = @import("tui/screen.zig");
    _ = @import("tui/layout.zig");
    _ = @import("tui/term.zig");
    _ = @import("tui/theme.zig");
    _ = @import("tui/app.zig");
    _ = @import("tui/screens/desk.zig");
    _ = @import("tui/screens/map.zig");
    _ = @import("tui/screens/forces.zig");
    _ = @import("tui/screens/contracts.zig");
    _ = @import("tui/screens/ledger.zig");
    _ = @import("tui/screens/supply.zig");
    _ = @import("tui/screens/hq.zig");
    _ = @import("tui/screens/lab.zig");
    _ = @import("tui/screens/people.zig");
    _ = @import("tui/screens/market.zig");
    _ = @import("tui/png.zig");
    _ = @import("tui/emblem.zig");
    _ = @import("tui/splash.zig");
    _ = @import("tui/music.zig");
    _ = @import("tui/paths.zig");
}

// A filtered test build (`zig build test-scoped`, docs/scoped-gate.py) finds
// the tests of a file only when it analyses that file. The block above is
// analysed under every filter; the files below hold tests but are reached
// only from function bodies, which a filtered build may skip. The commit gate
// adds this test to every client scope and fails when a test-bearing client
// file is neither imported above nor here.
test "scoped gate: discover every client test file" {
    _ = @import("tui/keys.zig");
}

const std = @import("std");
const game = @import("game");
const paths = @import("tui/paths.zig");

const Command = game.commands.Command;

pub fn main(init: std.process.Init) !void {
    var session = try game.lobby.Session.fresh(init.gpa, 3025);
    defer session.close();

    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.next(); // exe name
    var repl = false;
    var tui = false;
    var ascii = false;
    var no_splash = false;
    var no_music = false;
    var data_dir: ?[]const u8 = null;
    var store_arg: ?[:0]const u8 = null;
    var seed: ?u64 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--keys-markdown")) {
            // The key reference block for docs/tui.md, from the binding tables.
            std.debug.print("{s}\n", .{try @import("tui/app.zig").App.keysMarkdown(init.arena.allocator())});
            return;
        }
        if (std.mem.eql(u8, arg, "--repl")) repl = true;
        if (std.mem.eql(u8, arg, "--tui")) tui = true;
        if (std.mem.eql(u8, arg, "--ascii")) ascii = true;
        if (std.mem.eql(u8, arg, "--no-splash")) no_splash = true;
        if (std.mem.eql(u8, arg, "--no-music")) no_music = true;
        if (std.mem.eql(u8, arg, "--store")) store_arg = args.next() orelse store_arg;
        if (std.mem.eql(u8, arg, "--data")) data_dir = args.next() orelse data_dir;
        if (std.mem.eql(u8, arg, "--seed")) {
            // A fixed wizard seed for scripted runs; a bad value is refused, not defaulted.
            const text = args.next() orelse {
                std.debug.print("--seed needs a number\n", .{});
                return error.InvalidArgument;
            };
            seed = std.fmt.parseInt(u64, text, 10) catch {
                std.debug.print("--seed: '{s}' is not an unsigned 64-bit integer\n", .{text});
                return error.InvalidArgument;
            };
        }
    }

    // Without --store the save lives beside the binary in a source tree and
    // in the per-user data directory for an installed copy (tui/paths.zig).
    const store_path = store_arg orelse
        try paths.defaultStore(init.io, init.arena.allocator(), init.environ_map);

    if (tui) {
        try @import("tui/app.zig").run(init.io, init.gpa, init.environ_map, store_path, .{ .ascii = ascii, .no_splash = no_splash, .no_music = no_music, .data_dir = data_dir, .seed = seed });
    } else if (repl) {
        try runRepl(&session, init.io, init.gpa, store_path);
    } else {
        try runDemo(session.state(), init.gpa);
    }
}

fn printCampaigns(lobby: game.lobby.Lobby, al: std.mem.Allocator) !void {
    const list = lobby.allCampaigns(al) catch |err| {
        std.debug.print("could not read the campaign registry: {s}\n", .{game.cli.errorText(err)});
        return err;
    };
    if (list.len == 0) {
        std.debug.print("no saved campaigns.\n", .{});
        return;
    }
    std.debug.print("campaigns (most recently saved first):\n", .{});
    for (list) |c| {
        std.debug.print("  [{d}] {s} — commander {s} — {s} (day {d})\n", .{ c.id, c.name.terminal(al) catch "?", c.commander.terminal(al) catch "?", c.date, c.day });
    }
}

const q = game.queries;

/// Print a query's lines, markup stripped (the console has no colour).
fn printLines(al: std.mem.Allocator, lines: []const []const u8, indent: []const u8) !void {
    for (lines) |l| std.debug.print("{s}{s}\n", .{ indent, try q.stripMarks(al, l) });
}

fn writeArtilleryId(al: std.mem.Allocator, gs: *game.state.GameState, fid: game.types.ArtilleryFormationId, out: *std.Io.Writer) !void {
    const detail = try q.artilleryDetailLines(al, gs, fid);
    if (detail.len == 0) {
        try out.print("{s}\n", .{game.cli.errorText(error.NoSuchArtilleryFormation)});
    } else {
        for (detail) |line| try out.print("{s}\n", .{try q.stripMarks(al, line)});
    }
}

/// Print a query's table, markup stripped.
fn printTable(al: std.mem.Allocator, cols: []const game.table.Col, rows: anytype, indent: []const u8) !void {
    const t = try q.tableOf(al, cols, rows);
    printLines(al, t.render(al) catch return, indent) catch |err| showError(err);
}

/// Clear whatever is holding the turn: fight the due engagement with the
/// unattended orders, read the after-action, answer the battle decision
/// with its default. The demo is an unattended run, so it takes the default
/// every time — the point is that it never advances past a fight without
/// fighting and acknowledging it.
fn clearTurnHolds(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    while (true) switch (q.turnHold(gs)) {
        .none => return,
        .after_action => |id| {
            if (try q.battleReport(al, gs, id)) |lines| {
                if (lines.len > 0) std.debug.print("        after-action: {s}\n", .{lines[0]});
            }
            _ = try game.commands.execute(gs, .{ .read_report = id });
        },
        .decision => |id| {
            const ev = try q.pendingDecision(al, gs, id) orelse return;
            std.debug.print("        battle decision: taking the default — \"{s}\"\n", .{ev.default_option});
            _ = try game.commands.execute(gs, .{ .resolve_decision = .{ .event = id, .choice = ev.default_choice } });
        },
        .engagement => |id| {
            const view = try q.battlePhaseReport(al, gs, id) orelse return;
            std.debug.print("        battle: {s}\n", .{view.default_order.label()});
            _ = try game.commands.execute(gs, .{ .battle_order = .{ .contract = id, .order = view.default_order } });
        },
    };
}

fn runDemo(gs: *game.state.GameState, gpa: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const al = arena.allocator();
    std.debug.print("=== IRON LEDGER — scripted demo ===\n\n", .{});

    // Character creation: a Capellan ex-quartermaster stands up shop at home.
    _ = try game.commands.execute(gs, .{ .create_commander = .{
        .name = "Erik Kalmar",
        .origin = .CC,
        .profession = .quartermaster,
    } });
    _ = try game.commands.execute(gs, .{ .rename_outfit = "Kalmar's Free Legion" });
    const co = (try game.commands.execute(gs, .{ .new_company = "Alpha Company" })).created_force;

    printHqs(gs, al) catch |err| showError(err);
    std.debug.print("{s}\n{s}\n\n", .{ try q.commanderLine(al, gs), try q.payrollLine(al, gs) });
    printOffers(gs, al) catch |err| showError(err);

    // Hunt the monthly boards for combat-class work: a raid
    // start-to-finish, battles resolved hands-off.
    var pick_id: ?game.types.ContractId = null;
    var hunts: u32 = 0;
    while (pick_id == null and hunts < 8) : (hunts += 1) {
        const board = (try q.contracts(al, gs, .none)).board;
        // Prefer in-ring combat work; take a beachhead raid over waiting.
        for (board) |offer| if (!offer.kind.isGarrisonClass() and !offer.beachhead) {
            pick_id = offer.id;
            break;
        };
        if (pick_id == null) for (board) |offer| if (!offer.kind.isGarrisonClass()) {
            pick_id = offer.id;
            break;
        };
        if (pick_id == null) _ = try game.commands.execute(gs, .{ .advance_days = 30 });
    }
    const accepted = try game.commands.execute(gs, .{ .accept_contract = .{ .offer = pick_id orelse @as(game.types.ContractId, @enumFromInt(1)), .company = co } });
    std.debug.print("\nAccepted — {s}\n", .{(try q.acceptedLine(al, gs, accepted.contract)) orelse ""});

    // Fund the deployment — an initial courier plus a standing
    // top-up policy so the company can pay its suppliers in the field.
    _ = try game.commands.execute(gs, .{ .transfer = .{ .from = .outfit, .to = .{ .company = co }, .amount = 300_000 } });
    _ = try game.commands.execute(gs, .{ .set_policy = .{ .entity = .{ .company = co }, .floor = 200_000, .monthly_cap = 400_000 } });
    std.debug.print("Dispatched 300k operating funds by courier; standing policy: top up to 200k monthly.\n", .{});
    std.debug.print("\nStores at departure:\n", .{});
    printSupplies(gs, al) catch |err| showError(err);

    // The HQ works while the company is away — capital by
    // courier for a warehouse expansion, and two side torsos fabricated for
    // the inevitable.
    const seat = (try q.hqList(al, gs))[0].id;
    _ = try game.commands.execute(gs, .{ .transfer = .{ .from = .outfit, .to = .{ .hq = seat }, .amount = 2_000_000 } });
    _ = try game.commands.execute(gs, .{ .advance_days = 3 }); // the courier's three days of paperwork
    _ = game.commands.execute(gs, .{ .upgrade_facility = .{ .hq = seat, .kind = .warehouse } }) catch |err| {
        std.debug.print("upgrade refused: {s}\n", .{game.cli.errorText(err)});
    };
    _ = game.commands.execute(gs, .{ .fabricate = .{ .hq = seat, .part_key = "comp_torso", .quantity = 2 } }) catch |err| {
        std.debug.print("fabrication refused: {s}\n", .{game.cli.errorText(err)});
    };
    std.debug.print("\nHQ operations queued:\n", .{});
    printProjects(gs, al) catch |err| showError(err);
    printBays(gs, al) catch |err| showError(err);

    // Run it month by month until completion (report capped at a year).
    // Turn-based: decisions land in the inbox; the demo answers the first
    // one by hand and lets later ones default at their deadlines. A
    // battle is different — the turn stops on the day it
    // lands and waits, so the demo plays the month out in whatever pieces
    // the fighting leaves it, reading and answering as it goes.
    var answered_one = false;
    for (0..12) |month| {
        var left: u32 = 30;
        while (left > 0) {
            try clearTurnHolds(gs, al);
            const r = try game.commands.execute(gs, .{ .advance_days = left });
            if (r.days_advanced == 0) break; // refused for a reason of its own
            left -= @intCast(r.days_advanced);
        }
        try clearTurnHolds(gs, al);
        const st = try q.status(al, gs);
        const active = (try q.contracts(al, gs, .none)).active;
        const running = active.len > 0;
        var on_station = false;
        for (active) |row| if (row.status) |cs| if (cs == .active) {
            on_station = true;
        };

        // Keep the field stores fed — monthly reload orders shipped
        // to the company (paid by the HQ, freight included), refused if the
        // trucks are already full.
        if (on_station) {
            var ordered: u32 = 0;
            for (game.part.munition_keys) |key| {
                if (game.commands.execute(gs, .{ .order_part = .{ .part_key = key, .quantity = 3, .dest = .{ .company = co } } })) |_| {
                    ordered += 3;
                } else |_| {}
            }
            _ = game.commands.execute(gs, .{ .order_part = .{ .part_key = "provisions", .quantity = 15, .dest = .{ .company = co } } }) catch |err| std.debug.print("order part refused: {s}\n", .{game.cli.errorText(err)});
            if (ordered > 0) std.debug.print("        resupply ordered: {d}t munitions + provisions to the field\n", .{ordered});
        }
        std.debug.print("  month {d:>2}: funds {s} ({s}){s}\n", .{
            month + 1, st.funds, if (running) "running" else "over",
            if (st.inbox > 0) " — decision in inbox" else "",
        });
        if (!answered_one) if (try q.firstPendingDecision(al, gs)) |ev| {
            std.debug.print("        answering [{s}] with option 0: \"{s}\"\n", .{ ev.kind, ev.first_option });
            _ = try game.commands.execute(gs, .{ .resolve_decision = .{ .event = ev.event, .choice = 0 } });
            answered_one = true;
        };
        if (!running) break;
    }

    // The tour ended, but the company is still out there. Bring
    // it home (an idle recall is free; a mid-contract recall is a breach).
    std.debug.print("\n--- contract control ---\n", .{});
    printContracts(gs, al) catch |err| showError(err);
    _ = game.commands.execute(gs, .{ .recall_company = co }) catch |err| std.debug.print("recall refused: {s}\n", .{game.cli.errorText(err)});
    while (!q.companyAtHome(gs, co)) _ = try game.commands.execute(gs, .{ .advance_days = 5 });

    // The rotation arc — come home worn, rest, heal, train.
    std.debug.print("\n--- tour over: readiness on return ---\n", .{});
    printReadiness(gs, al) catch |err| showError(err);
    // The desk on return — assignments, the medbay, and what
    // the checklist would stop you on before the next turn.
    printLines(al, try q.companyRoster(al, gs, co), "") catch |err| showError(err);
    printLines(al, try q.medbay(al, gs), "") catch |err| showError(err);
    _ = try printChecklist(gs, al);

    // Send the highest-XP healthy mekwarrior to gunnery school, then rest
    // the company for two months at home.
    var best: ?q.PersonRow = null;
    for ((try q.people(al, gs, .combat)).rows) |row| {
        if (row.role != .mekwarrior or !row.active) continue;
        if (best == null or row.xp > best.?.xp) best = row;
    }
    if (best) |row| {
        const who = (try q.personLine(al, gs, row.id)) orelse "";
        if (game.commands.execute(gs, .{ .train = .{ .person = row.id, .skill = .piloting_mek } })) |_| {
            std.debug.print("\n{s} ({d} xp) reports to the training ground.\n", .{ who, row.xp });
        } else |err| {
            std.debug.print("\ntraining refused for {s}: {s}\n", .{ who, game.cli.errorText(err) });
        }
    }
    _ = try game.commands.execute(gs, .{ .advance_days = 60 });

    std.debug.print("\n--- after two months of rest and refit ---\n", .{});
    printReadiness(gs, al) catch |err| showError(err);

    // Into the lab. Swap the first mek's first weapon for a small
    // laser off the staples shelf — a class-B, like-for-like refit the
    // level-1 bay can do.
    std.debug.print("\n--- the MekLab ---\n", .{});
    var lab_uid: game.types.UnitId = .none;
    for (try q.toeFiltered(al, gs, .{ .company = co })) |row| if (row.unit != .none) {
        lab_uid = row.unit;
        break;
    };
    if (lab_uid != .none) {
        const lab = try q.lab(al, gs, lab_uid);
        // The HQ buys the part off its own board — so fund the HQ first
        // (its treasury has been paying for the warehouse and the bays).
        _ = game.commands.execute(gs, .{ .transfer = .{ .from = .outfit, .to = .{ .hq = seat }, .amount = 3_000_000 } }) catch |err| std.debug.print("transfer refused: {s}\n", .{game.cli.errorText(err)});
        _ = try game.commands.execute(gs, .{ .advance_days = 3 });
        if (q.listingId(gs, "slas", true)) |lid| {
            _ = game.commands.execute(gs, .{ .buy_listing = .{ .listing = lid, .buyer = .{ .hq = seat } } }) catch |err| std.debug.print("buy refused: {s}\n", .{game.cli.errorText(err)});
        }
        if (lab.mounts.len > 0) {
            const m = lab.mounts[0];
            _ = game.commands.execute(gs, .{ .refit_remove = .{ .unit = lab_uid, .slot_key = m.slot_key } }) catch |err| std.debug.print("refit remove refused: {s}\n", .{game.cli.errorText(err)});
            _ = game.commands.execute(gs, .{ .refit_install = .{ .unit = lab_uid, .location = m.location orelse .ra, .part_key = "slas" } }) catch |err| std.debug.print("refit install refused: {s}\n", .{game.cli.errorText(err)});
        }
        printLab(gs, al, lab_uid) catch |err| showError(err);
        if (game.commands.execute(gs, .{ .refit_commit = lab_uid })) |_| {
            _ = try game.commands.execute(gs, .{ .advance_days = 10 });
            std.debug.print("after the bay:\n", .{});
            printLab(gs, al, lab_uid) catch |err| showError(err);
        } else |err| std.debug.print("refit refused: {s}\n", .{game.cli.errorText(err)});
    }

    // The beachhead loop. The contract planet is a place the
    // outfit has worked — found a field HQ there, fund it, link it home, and
    // start the long project that turns a toehold into a ring.
    std.debug.print("\n--- the network: beachhead → field HQ → regional ---\n", .{});
    const worked = q.firstContractPlanet(gs) orelse "";
    if (game.commands.execute(gs, .{ .found_hq = .{ .name = "Firebase Kalmar", .planet_key = worked } })) |_| {
        const hqs = try q.hqList(al, gs);
        const fb = hqs[hqs.len - 1].id;
        // The upgrade is only worth waiting on once its money is on the
        // road: without the courier the outfit would sit out a quarter's
        // payroll for a build it cannot pay for.
        if (game.commands.execute(gs, .{ .transfer = .{ .from = .outfit, .to = .{ .hq = fb }, .amount = 3_500_000 } })) |_| {
            _ = try game.commands.execute(gs, .{ .link = .{ .a = seat, .b = fb, .level = 1 } });
            _ = try game.commands.execute(gs, .{ .advance_days = 30 }); // the courier arrives
            _ = game.commands.execute(gs, .{ .upgrade_tier = fb }) catch |err| std.debug.print("tier upgrade refused: {s}\n", .{game.cli.errorText(err)});
            _ = try game.commands.execute(gs, .{ .advance_days = 95 }); // unstaffed paperwork (21) + 60-day build
            _ = try game.commands.execute(gs, .{ .autostaff = fb }); // a ring needs a back office
            if (game.commands.execute(gs, .{ .new_company_at = .{ .name = "Bravo Company", .hq = fb } })) |_| {
                std.debug.print("Bravo Company stood up at the new regional HQ.\n", .{});
            } else |err| std.debug.print("second company refused: {s}\n", .{game.cli.errorText(err)});
        } else |err| std.debug.print("courier refused: {s} — the firebase stays a toehold\n", .{game.cli.errorText(err)});
        printHqs(gs, al) catch |err| showError(err);
        printLines(al, try q.logLines(al, gs, 5, .{ .category = .construction }), "  ") catch |err| showError(err);
    } else |err| std.debug.print("founding refused: {s}\n", .{game.cli.errorText(err)});

    std.debug.print("\nCampaign log (last 12):\n", .{});
    printLines(al, try q.logLines(al, gs, 12, .all), "  ") catch |err| showError(err);

    // Money lives in places. Books per entity.
    std.debug.print("\n--- treasuries & per-entity books ---\n", .{});
    printTreasuries(gs, al) catch |err| showError(err);
    const st = try q.status(al, gs);
    printLines(al, try q.pnlLines(al, gs, 0, st.day, .{ .hq = seat }), "") catch |err| showError(err);
    printLines(al, try q.pnlLines(al, gs, 0, st.day, .{ .company = co }), "") catch |err| showError(err);
    std.debug.print("Battle log for company {d} only:\n", .{@intFromEnum(co)});
    printLines(al, try q.logLines(al, gs, 6, .{ .category = .battle }), "  ") catch |err| showError(err);
    std.debug.print("\nStores on return:\n", .{});
    printSupplies(gs, al) catch |err| showError(err);
    printDemand(gs, al) catch |err| showError(err);
    std.debug.print("\nHQ after the tour:\n", .{});
    printProjects(gs, al) catch |err| showError(err);
    printBays(gs, al) catch |err| showError(err);
    printStaff(gs, al) catch |err| showError(err);

    // The hangar after months in the field — quality drift, broken
    // slots, and the spares pipeline.
    std.debug.print("\n{s}\n", .{try q.hangarSummaryLine(al, gs)});

    std.debug.print("\n", .{});
    printLines(al, try q.pnlLines(al, gs, 0, st.day, .all), "") catch |err| showError(err);
    std.debug.print("State hash (golden master): {x}\n", .{game.digest.stateHash(gs)});
    std.debug.print("Run with `zig build run -- --repl` for the interactive loop.\n", .{});
}

/// The MekLab view: the same query the client's Lab screen draws.
fn printLab(gs: *game.state.GameState, al: std.mem.Allocator, uid: game.types.UnitId) !void {
    const view = try q.lab(al, gs, uid);
    std.debug.print("LAB {s}\n", .{q.stripMarks(al, view.title) catch view.title});
    printLines(al, view.budget, "  ") catch |err| showError(err);
    std.debug.print("  mounts:\n", .{});
    for (view.mounts) |m| std.debug.print("    {s}\n", .{q.stripMarks(al, m.text) catch m.text});
    printLines(al, view.plan, "  ") catch |err| showError(err);
    std.debug.print("  RULES: {s}\n", .{if (view.legal) "legal fit." else "ILLEGAL"});
}

/// Contracts with their win condition and where the companies stand.
fn printContracts(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    printLines(al, q.contractLines(al, gs) catch return, "") catch |err| showError(err);
}

fn printHqs(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    for (try q.hqList(al, gs)) |row| {
        std.debug.print("{s}\n", .{row.title_line});
        printLines(al, q.hqCompanies(al, gs, row.id) catch |err| {
            showError(err);
            continue;
        }, "    ") catch |err| showError(err);
    }
    printLines(al, q.hqLinks(al, gs) catch return, "  ") catch |err| showError(err);
}

fn printOffers(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    const c = try q.contracts(al, gs, .none);
    std.debug.print("Contract board ({d} offers):\n", .{c.board.len});
    printTable(al, q.board_cols, c.board, "  ") catch |err| showError(err);
    for (c.board) |row| {
        const brief = (q.offerBrief(al, gs, row.id) catch |err| {
            showError(err);
            continue;
        }) orelse continue;
        const text = q.stripMarks(al, brief) catch |err| {
            showError(err);
            continue;
        };
        std.debug.print("  #{d} {s}\n", .{ @intFromEnum(row.id), text });
    }
    std.debug.print("  (* = beachhead: premium pay, hardship costs, slow resupply · `candidates <offer#>` ranks the companies that could go)\n", .{});
    const arty_rows = q.artilleryOfferRows(al, gs) catch |err| {
        showError(err);
        return;
    };
    if (arty_rows.len > 0) {
        std.debug.print("Artillery offers ({d}):\n", .{arty_rows.len});
        for (arty_rows) |r| {
            const text = q.stripMarks(al, r.text) catch |err| {
                showError(err);
                continue;
            };
            std.debug.print("  {s}\n", .{text});
        }
    }
}

fn printToe(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    const st = try q.status(al, gs);
    _ = st;
    for (try q.toe(al, gs)) |row| std.debug.print("{s}\n", .{q.stripMarks(al, row.text) catch row.text});
    std.debug.print("{s}\n", .{try q.payrollLine(al, gs)});
}

/// The per-company readiness report (ARCH §9.7): the P&L's companion —
/// profit is meaningless if the force that earned it is spent.
fn printReadiness(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    const rows = try q.readiness(al, gs);
    printTable(al, q.readiness_cols, rows, "") catch |err| showError(err);
    for (rows) |r| {
        const name = q.forceName(al, gs, r.company) catch "—";
        std.debug.print("\n[{d}] {s}\n", .{ @intFromEnum(r.company), q.stripMarks(al, name) catch name });
        printLines(al, q.readinessLines(al, gs, r.company) catch |err| {
            showError(err);
            continue;
        }, "  ") catch |err| showError(err);
    }
}

/// The Dragoons rating with its parts.
fn printRating(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    const r = try q.rating(al, gs);
    std.debug.print("Dragoons rating {s} ({d})\n", .{ r.letter, r.score });
    for (r.parts) |p| std.debug.print("  {s: <14} {d: >4}   {s}\n", .{ p.name, p.score, p.note });
}

/// Stocks at every site with tonnage vs. capacity; burn & days-of-supply
/// for deployed companies: the Supply screen's rows.
fn printSupplies(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    printLines(al, (try q.supply(al, gs)).rows, "") catch |err| showError(err);
}

/// Parts needed to fix what's broken: the depot's and the sites' ledgers.
fn printDemand(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    printLines(al, q.demandLines(al, gs) catch return, "") catch |err| showError(err);
}

/// The end-turn checklist. Returns how many warnings printed.
/// Print the checklist; returns how many rows the end-turn prompt asks
/// about (Desk notes print with a space and never gate `day`).
fn printChecklist(gs: *game.state.GameState, al: std.mem.Allocator) !usize {
    const d = try q.desk(al, gs, 0);
    var asks: usize = 0;
    for (d.checklist) |w| {
        if (w.prompts) asks += 1;
    }
    if (asks == 0) std.debug.print("END-TURN CHECKLIST: all clear.\n", .{}) else std.debug.print("END-TURN CHECKLIST ({d}):\n", .{asks});
    for (d.checklist) |w| std.debug.print("  {s} {s}\n", .{ if (w.urgent) "!" else if (w.prompts) "·" else " ", q.stripMarks(al, w.text) catch w.text });
    return asks;
}

fn printBays(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    for (try q.hqList(al, gs)) |h| printLines(al, q.bays(al, gs, h.id) catch |err| {
        showError(err);
        continue;
    }, "") catch |err| showError(err);
}

fn printProjects(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    for (try q.hqList(al, gs)) |h| printLines(al, q.projects(al, gs, h.id) catch |err| {
        showError(err);
        continue;
    }, "") catch |err| showError(err);
}

/// The back office: posted admins by role.
fn printStaff(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    for (try q.hqList(al, gs)) |h| {
        std.debug.print("hq:{d} {s} back office:\n", .{ @intFromEnum(h.id), h.name.terminal(al) catch "?" });
        for (q.backOffice(al, gs, h.id) catch |err| {
            showError(err);
            continue;
        }) |row| {
            std.debug.print("    {s:<16} x{d:<3} of {d} best skill {d}\n", .{ @tagName(row.role), row.have, row.need, row.best_skill });
        }
    }
}

fn printTreasuries(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    const led = try q.ledger(al, gs, .outfit, 31, 0);
    printTable(al, q.treasury_cols, led.treasuries, "") catch |err| showError(err);
    printLines(al, led.extras, "") catch |err| showError(err);
}

fn printStatus(gs: *game.state.GameState, al: std.mem.Allocator) !void {
    const st = try q.status(al, gs);
    std.debug.print("{s} (day {d}) | funds {s} | rep {d} | people {d} | hulls {d} | inbox {d} | checklist {d} ({d} urgent)\n", .{
        st.date, st.day, st.funds, st.reputation, st.people, st.hulls, st.inbox, st.checklist, st.urgent,
    });
}

fn runRepl(session: *game.lobby.Session, io: std.Io, gpa: std.mem.Allocator, store_path: [:0]const u8) !void {
    // The campaign the verbs act on; `load` and `new` replace the session.
    var gs = session.state();
    // The save store: one file, many campaigns.
    var lobby = game.lobby.Lobby.open(store_path) catch |err| {
        std.debug.print("could not open save store '{s}': {s}\n", .{ store_path, game.cli.errorText(err) });
        return err;
    };
    defer lobby.close();
    std.debug.print("save store: {s}\n", .{store_path});
    {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        printCampaigns(lobby, arena.allocator()) catch |err| showError(err);
        std.debug.print(
            \\=== IRON LEDGER — command console ===
            \\          save | campaigns | load <id> | delete <id> | new (fresh campaign) | quit
            \\views:    status | toe | hqs | offers | contracts | roster [co:<id>|hq:<id>] | medbay | hall [filter]
            \\          checklist | inbox | battles [id] | log [n] [filter] | pnl | ledger | treasuries | units | parts | orders | sop | candidates <offer#>
            \\          shop | supplies | demand | bays | projects | staff | lab <unit> | readiness | rating | summary | manning co:<id>
            \\          artillery [<formation-id>]   (artillery list or formation detail)
            \\          mech <unit id>   (hull lifecycle: combat history, maintenance log, ownership chain)
            \\          who [<faction>|<world>|<contract id>]   (leaders; a faction's leader and governors; a world's governor; a contract's governor and leaders)
            \\          conflicts   (the wars the powers have discovered: sides, status, strike and resolution days, and cause)
            \\          news [n]   (the newest n news items heard within reach of an HQ or company, newest first)
            \\          briefing <contract id>   (battle orders before contact: `confirm`, `rush`, `roe`, `role`)
            \\turn:     day [n] [force]   (the checklist gates it)
            \\commands: `help` lists every verb with its usage — the same verbs the TUI's `:` line takes
            \\factions: LC DC FS CC FWL — professions: quartermaster paymaster chief_engineer line_officer
            \\data:     {s}
            \\
        , .{game.dataProvenance(arena.allocator()) catch "stock tables (data/)"});
    }

    var stdin_buf: [4096]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().readerStreaming(io, &stdin_buf);
    const in = &stdin_reader.interface;

    repl: while (true) {
        std.debug.print("> ", .{});
        const raw_line = (try in.takeDelimiter('\n')) orelse break;
        // Windows consoles and piped files end lines with CRLF; drop the
        // trailing carriage return so a single-word verb like `quit` matches.
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        var tokens = std.mem.tokenizeScalar(u8, line, ' ');
        const verb = tokens.next() orelse continue;

        if (std.mem.eql(u8, verb, "quit")) break;

        // Every view is drawn from a per-line arena: the queries fill it,
        // the console prints it, the line ends, it is gone.
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const al = arena.allocator();

        if (std.mem.eql(u8, verb, "save")) {
            lobby.save(session, 0) catch |err| {
                std.debug.print("save failed: {s}\n", .{game.cli.errorText(err)});
                continue;
            };
            const st = try q.status(al, gs);
            std.debug.print("saved campaign \"{s}\" at day {d}\n", .{ st.outfit_name.terminal(al) catch "?", st.day });
        } else if (std.mem.eql(u8, verb, "campaigns")) {
            printCampaigns(lobby, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "load")) {
            const id = std.fmt.parseInt(i64, tokens.next() orelse "", 10) catch {
                std.debug.print("usage: load <campaign id>  (see `campaigns`)\n", .{});
                continue;
            };
            const loaded = game.lobby.Session.load(lobby, gpa, id) catch |err| {
                std.debug.print("load failed: {s}\n", .{game.cli.errorText(err)});
                continue;
            };
            session.close();
            session.* = loaded;
            gs = session.state();
            std.debug.print("loaded campaign [{d}] \"{s}\"\n", .{ id, try (try q.status(al, gs)).outfit_name.terminal(al) });
            printStatus(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "delete")) {
            const id = std.fmt.parseInt(i64, tokens.next() orelse "", 10) catch {
                std.debug.print("usage: delete <campaign id>\n", .{});
                continue;
            };
            lobby.deleteCampaign(id, session) catch |err| {
                std.debug.print("delete failed: {s}\n", .{game.cli.errorText(err)});
                continue;
            };
            std.debug.print("deleted campaign [{d}]\n", .{id});
            printCampaigns(lobby, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "new")) {
            const st = try q.status(al, gs);
            const seed: u64 = @as(u64, st.day) + st.people + 1;
            const fresh = try game.lobby.Session.fresh(gpa, 3025 + seed);
            session.close();
            session.* = fresh;
            gs = session.state();
            std.debug.print("fresh campaign — `start <faction> <profession> <name>` to begin\n", .{});
        } else if (std.mem.eql(u8, verb, "status")) {
            printStatus(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "roster")) {
            const site: ?game.types.Site = if (tokens.next()) |tok| (game.cli.parseSite(tok) catch |err| {
                std.debug.print("{s}\n", .{game.cli.errorText(err)});
                continue;
            }) else null;
            if (site) |s| switch (s) {
                .company => |id| printLines(al, try q.companyRoster(al, gs, id), "") catch |err| showError(err),
                .hq => |id| printLines(al, try q.hqRoster(al, gs, id), "") catch |err| showError(err),
                .outfit => printTable(al, q.people_cols, (try q.people(al, gs, .all)).rows, "") catch |err| showError(err),
            } else printTable(al, q.people_cols, (try q.people(al, gs, .all)).rows, "") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "medbay")) {
            printLines(al, try q.medbay(al, gs), "") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "hall")) {
            const filter = q.parseHallFilter(tokens.next()) catch |err| {
                std.debug.print("{s} — usage: hall [all|combat|techs|medical|admin_command|admin_logistics|admin_transport|admin_hr|admin_finance|other]\n", .{game.cli.errorText(err)});
                continue;
            };
            const lines = try q.hallAll(al, gs, filter);
            if (lines.len == 0) std.debug.print("no candidates on any board.\n", .{}) else printLines(al, lines, "") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "checklist")) {
            _ = printChecklist(gs, al) catch |err| {
                showError(err);
                continue;
            };
        } else if (std.mem.eql(u8, verb, "toe")) {
            printToe(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "hqs")) {
            printHqs(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "offers")) {
            printOffers(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "artillery")) {
            switch (parseArtilleryArg(&tokens)) {
                .usage => {
                    std.debug.print("usage: artillery [<formation-id>]\n", .{});
                },
                .id => |fid| {
                    var stderr_buf: [64]u8 = undefined;
                    const locked = std.debug.lockStderr(&stderr_buf);
                    defer std.debug.unlockStderr();
                    writeArtilleryId(al, gs, fid, &locked.file_writer.interface) catch |err| showError(err);
                },
                .none => {
                    const rows = q.artilleryFormationRows(al, gs) catch |err| {
                        showError(err);
                        continue;
                    };
                    if (rows.len == 0) {
                        std.debug.print("no artillery formations.\n", .{});
                    } else {
                        for (rows) |r| {
                            const text = q.stripMarks(al, r.text) catch |err| {
                                showError(err);
                                continue;
                            };
                            std.debug.print("{s}\n", .{text});
                        }
                    }
                },
            }
        } else if (std.mem.eql(u8, verb, "who")) {
            const request = q.parseWho(tokens.next(), tokens.next()) catch |err| {
                std.debug.print("{s} — usage: who [<faction-key>|<planet-key>|<contract-id>]\n", .{game.cli.errorText(err)});
                continue;
            };
            // A world's rulers and a contract's seats each print their
            // relation rows, then their history rows, beneath them; the
            // leader and faction lists do not.
            var texts: std.ArrayListUnmanaged([]const u8) = .empty;
            switch (request) {
                .personages => |filter| {
                    const rows = q.personageRows(al, gs, filter) catch |err| {
                        showError(err);
                        continue;
                    };
                    if (rows.len == 0) std.debug.print("no personage holds a seat there.\n", .{});
                    for (rows) |r| {
                        try texts.append(al, r.text);
                        if (filter != .planet) continue;
                        const relations = q.personageRelationRows(al, gs, r.id) catch |err| {
                            showError(err);
                            continue :repl;
                        };
                        for (relations) |rel| try texts.append(al, rel.text);
                        const history = q.personageHistoryRows(al, gs, r.id) catch |err| {
                            showError(err);
                            continue :repl;
                        };
                        for (history) |h| try texts.append(al, h.text);
                    }
                },
                .contract => |cid| {
                    const rows = q.contractWhosWho(al, gs, cid) catch |err| {
                        showError(err);
                        continue;
                    };
                    for (rows) |r| {
                        try texts.append(al, r.text);
                        for (r.relations) |rel| try texts.append(al, rel.text);
                        for (r.history) |h| try texts.append(al, h.text);
                    }
                },
            }
            for (texts.items) |raw| {
                const text = q.stripMarks(al, raw) catch |err| {
                    showError(err);
                    continue;
                };
                std.debug.print("{s}\n", .{text});
            }
        } else if (std.mem.eql(u8, verb, "conflicts")) {
            if (tokens.next() != null) {
                std.debug.print("usage: conflicts\n", .{});
                continue;
            }
            const rows = q.conflictRows(al, gs) catch |err| {
                showError(err);
                continue;
            };
            if (rows.len == 0) std.debug.print("no conflict is known.\n", .{});
            for (rows) |r| {
                const text = q.stripMarks(al, r.text) catch |err| {
                    showError(err);
                    continue;
                };
                std.debug.print("{s}\n", .{text});
            }
        } else if (std.mem.eql(u8, verb, "news")) {
            const count = game.cli.parseNewsCount(&tokens, q.newswire_rows) catch |err| {
                std.debug.print("{s} — usage: {s}\n", .{ game.cli.errorText(err), game.cli.usage("news").? });
                continue;
            };
            const rows = q.newsRows(al, gs, count) catch |err| {
                showError(err);
                continue;
            };
            if (rows.len == 0) std.debug.print("no news within reach.\n", .{});
            for (rows) |r| {
                const text = q.stripMarks(al, r.text) catch |err| {
                    showError(err);
                    continue;
                };
                std.debug.print("{s}\n", .{text});
            }
        } else if (std.mem.eql(u8, verb, "candidates")) {
            const raw = std.fmt.parseInt(u32, tokens.next() orelse "0", 10) catch {
                std.debug.print("usage: candidates <offer-id>\n", .{});
                continue;
            };
            printTable(al, q.candidates_cols, try q.offerCandidates(al, gs, @enumFromInt(raw)), "") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "readiness")) {
            printReadiness(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "rating")) {
            printRating(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "summary")) {
            printLines(al, try q.summary(al, gs), "") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "inbox")) {
            printLines(al, try q.inboxLines(al, gs), "") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "battles")) {
            // battles           — the engagements still on record
            // battles <id>      — that one's after-action, in full
            if (tokens.next()) |tok| {
                const raw = std.fmt.parseInt(u32, tok, 10) catch {
                    std.debug.print("usage: battles [id]\n", .{});
                    continue;
                };
                const id: game.types.BattleId = @enumFromInt(raw);
                if (try q.battleReport(al, gs, id)) |lines| {
                    printLines(al, lines, "") catch |err| showError(err);
                } else {
                    std.debug.print("no engagement on record with that id — `battles` lists them\n", .{});
                }
            } else {
                const rows = try q.battleList(al, gs);
                if (rows.len == 0) {
                    std.debug.print("no engagements on record yet.\n", .{});
                } else {
                    std.debug.print("AFTER-ACTION REPORTS ({d} on record, newest first — `battles <id>` reads one):\n", .{rows.len});
                    printTable(al, q.battle_cols, rows, "  ") catch |err| showError(err);
                }
            }
        } else if (std.mem.eql(u8, verb, "log")) {
            // log [n] [filter] — optional count first, then optional filter
            // through the canonical parser (rule 10).
            var n: usize = 10;
            if (tokens.peek()) |tok| {
                if (std.fmt.parseInt(usize, tok, 10)) |v| {
                    n = v;
                    _ = tokens.next();
                } else |_| {}
            }
            const filter = game.cli.parseLogFilter(&tokens) catch |err| {
                std.debug.print("{s} — usage: log [n] [battle|decision|delivery|...|co:<id>|hq:<id>|contract:<id>]\n", .{game.cli.errorText(err)});
                continue;
            };
            printLines(al, try q.logLines(al, gs, n, filter), "  ") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "battle") and bareBattle(tokens)) {
            // battle <contract> — the battle screen; with an order word it
            // is the command (cli.parseCommand below).
            const id = std.fmt.parseInt(u32, tokens.next() orelse "", 10) catch {
                std.debug.print("usage: {s}\n", .{game.cli.usage("battle").?});
                continue;
            };
            const view = (try q.battlePhaseReport(al, gs, @enumFromInt(id))) orelse {
                std.debug.print("{s}\n", .{game.cli.errorText(error.NoEngagementDue)});
                continue;
            };
            printBattle(al, view) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "sop") and tokens.peek() == null) {
            printLines(al, try q.standingOrders(al, gs), "") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "treasuries")) {
            printTreasuries(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "ledger")) {
            // ledger [co:<id>|hq:<id>] — canonical filter (rule 10).
            const filter = game.cli.parseEntityFilter(&tokens) catch |err| {
                std.debug.print("{s} — usage: ledger [outfit|hq:N|co:N]\n", .{game.cli.errorText(err)});
                continue;
            };
            printLines(al, try q.ledgerLines(al, gs, filter, 15), "  ") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "units")) {
            const rows = try q.hangar(al, gs);
            std.debug.print("hangar ({d} hulls, worst value first — bill per point of contribution):\n", .{rows.len});
            printTable(al, q.hangar_cols, rows, "  ") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "parts")) {
            std.debug.print("spares:\n", .{});
            printLines(al, try q.spareLines(al, gs), "  ") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "orders")) {
            printLines(al, try q.orders(al, gs), "  ") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "lab")) {
            const uid = std.fmt.parseInt(u32, tokens.next() orelse "", 10) catch {
                std.debug.print("usage: lab <unit id>\n", .{});
                continue;
            };
            printLab(gs, al, @enumFromInt(uid)) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "mech")) {
            const uid = std.fmt.parseInt(u32, tokens.next() orelse "", 10) catch {
                std.debug.print("usage: mech <unit id>\n", .{});
                continue;
            };
            const unit_id: game.types.UnitId = @enumFromInt(uid);
            const hid = q.hullInstanceForUnit(gs, unit_id);
            if (hid == .none) {
                std.debug.print("usage: mech <unit id>\n", .{});
                continue;
            }
            printLines(al, try q.hullRecord(al, gs, hid), "") catch |err| showError(err);
            const combat = try q.hullCombatHistory(al, gs, hid);
            if (combat.len > 0) {
                std.debug.print("combat history:\n", .{});
                printLines(al, combat, "  ") catch |err| showError(err);
            }
            const maint = try q.hullMaintenanceLog(al, gs, hid);
            if (maint.len > 0) {
                std.debug.print("maintenance log:\n", .{});
                printLines(al, maint, "  ") catch |err| showError(err);
            }
            const chain = try q.hullOwnershipChain(al, gs, hid);
            if (chain.len > 0) {
                std.debug.print("ownership chain:\n", .{});
                printLines(al, chain, "  ") catch |err| showError(err);
            }
        } else if (std.mem.eql(u8, verb, "contracts")) {
            printContracts(gs, al) catch |err| showError(err);
            std.debug.print("standing:\n", .{});
            printLines(al, try q.standings(al, gs), "") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "bays")) {
            printBays(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "projects")) {
            printProjects(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "staff")) {
            printStaff(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "supplies")) {
            printSupplies(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "demand")) {
            printDemand(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "shop")) {
            const lines = try q.listings(al, gs);
            std.debug.print("site market ({d} listings):\n", .{lines.len});
            printLines(al, lines, "  ") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "pnl")) {
            // pnl [co:<id>|hq:<id>] — last q.pnl_window_days for the outfit or one entity.
            const filter = game.cli.parseEntityFilter(&tokens) catch |err| {
                std.debug.print("{s} — usage: pnl [outfit|hq:N|co:N]\n", .{game.cli.errorText(err)});
                continue;
            };
            printLines(al, try q.pnlDefault(al, gs, filter), "") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "day")) {
            // day [n] [force] — the end-turn checklist asks first: fix
            // it, or `day n force` to proceed regardless.
            const d = game.cli.parseDay(&tokens) catch |err| {
                std.debug.print("{s} — usage: {s}\n", .{ game.cli.errorText(err), game.cli.usage("day").? });
                continue;
            };
            const n = d.days;
            const force = d.force;
            const asks = printChecklist(gs, al) catch |err| {
                showError(err);
                continue;
            };
            if (!force and asks > 0) {
                std.debug.print("turn not ended — address the checklist or `day {d} force`\n", .{n});
                continue;
            }
            const r = game.commands.execute(gs, .{ .advance_days = n }) catch |err| {
                // The one error→sentence table (rule 10), not the enum name.
                std.debug.print("blocked: {s}\n", .{game.cli.errorText(err)});
                continue;
            };
            std.debug.print("advanced {d} day(s)\n", .{r.days_advanced});
            if (r.stopped != .none) std.debug.print("{s}\n", .{game.cli.advanceStopText(r.stopped)});
            if (r.contact != .none) std.debug.print("stopped for the contact warning: {s}\n", .{try q.contactWarning(al, gs, r.contact)});
            printStatus(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "next")) {
            // next [cap] — advance until the next stop, then the stop: its
            // reason, the quiet sentence, and the log since the advance began.
            const cv = (game.cli.parseClientVerb(verb, &tokens) catch |err| {
                std.debug.print("{s} — usage: {s}\n", .{ game.cli.errorText(err), game.cli.usage("next").? });
                continue;
            }) orelse unreachable;
            const cap: u32 = switch (cv) {
                .next => |v| v,
                else => unreachable,
            };
            const from_day = (try q.status(al, gs)).day;
            const r = game.commands.execute(gs, .{ .advance_until_stop = cap }) catch |err| {
                std.debug.print("blocked: {s}\n", .{game.cli.errorText(err)});
                continue;
            };
            std.debug.print("advanced {d} day(s)\n{s}\n", .{ r.days_advanced, game.cli.advanceStopText(r.stopped) });
            if (r.stopped == .bankrupt) {
                lobby.save(session, 0) catch |err| {
                    std.debug.print("GAME OVER — the final save failed: {s}\n", .{game.cli.errorText(err)});
                    continue;
                };
                std.debug.print("GAME OVER — the campaign is saved as it ended\n", .{});
                continue;
            }
            if (r.contact != .none) std.debug.print("stopped for the contact warning: {s}\n", .{try q.contactWarning(al, gs, r.contact)});
            if (try q.quietOutlook(al, gs)) |quiet| std.debug.print("{s}\n", .{quiet});
            printLines(al, try q.logSpan(al, gs, from_day), "  ") catch |err| showError(err);
            printStatus(gs, al) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "manning")) {
            const tok_m = tokens.next() orelse {
                std.debug.print("usage: manning co:<id>\n", .{});
                continue;
            };
            const site_m = game.cli.parseSite(tok_m) catch |err| {
                std.debug.print("{s}\n", .{game.cli.errorText(err)});
                continue;
            };
            if (site_m != .company) {
                std.debug.print("usage: manning co:<id>\n", .{});
                continue;
            }
            printTable(al, q.manning_cols, try q.manning(al, gs, site_m.company), "") catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "briefing")) {
            const id = std.fmt.parseInt(u32, tokens.next() orelse "", 10) catch {
                std.debug.print("usage: briefing <contract id>\n", .{});
                continue;
            };
            const view = (try q.battleOrders(al, gs, @enumFromInt(id))) orelse {
                std.debug.print("{s}\n", .{game.cli.errorText(error.NoContact)});
                continue;
            };
            printBattleOrders(al, view) catch |err| showError(err);
        } else if (std.mem.eql(u8, verb, "help") or std.mem.eql(u8, verb, "?")) {
            for (game.cli.verbs) |v| std.debug.print("  {s}\n", .{game.cli.usage(v) orelse v});
        } else {
            // Every command verb goes through the parser both frontends share.
            const parsed = game.cli.parseCommand(verb, &tokens) catch |err| {
                std.debug.print("{s} — usage: {s}\n", .{ game.cli.errorText(err), game.cli.usage(verb) orelse verb });
                continue;
            };
            const cmd = parsed orelse {
                std.debug.print("unknown command '{s}' — `help` lists the verbs\n", .{verb});
                continue;
            };
            const r = game.commands.execute(gs, cmd) catch |err| {
                std.debug.print("refused: {s}\n", .{game.cli.errorText(err)});
                if (err == error.IllegalFit) if (refitUnit(cmd)) |u| printLab(gs, al, u) catch |print_err| showError(print_err);
                continue;
            };
            printResult(gs, al, cmd, r) catch |err| showError(err);
        }
    }
}

/// `battle` with at most a contract after it is the screen, not a command.
fn bareBattle(tokens: std.mem.TokenIterator(u8, .scalar)) bool {
    var probe = tokens;
    _ = probe.next();
    return probe.next() == null;
}

/// The battle screen in the REPL: the phase report and each legal order
/// with the command line that gives it.
fn printBattle(al: std.mem.Allocator, view: q.BattlePhaseView) !void {
    std.debug.print("{s}\n", .{q.stripMarks(al, view.title) catch view.title});
    for (view.lines) |line| std.debug.print("  {s}\n", .{q.stripMarks(al, line) catch line});
    std.debug.print("  orders:\n", .{});
    for (view.orders) |o| std.debug.print("    {s: <28} {s}{s}{s}\n", .{
        try game.cli.battleCommandText(al, o.contract, o.order), q.stripMarks(al, o.text) catch o.text,
        if (o.locked.len > 0) " — " else "",
        o.locked,
    });
}

fn refitUnit(cmd: Command) ?game.types.UnitId {
    return switch (cmd) {
        .refit_install => |x| x.unit,
        .refit_remove => |x| x.unit,
        .refit_clear => |u| u,
        .refit_commit => |u| u,
        else => null,
    };
}

/// What the REPL says after a command lands: the canonical presenter sentence
/// (one owner: q.resultText), plus any REPL-only follow-up navigation.
fn printBattleOrders(al: std.mem.Allocator, view: q.BattleOrders) !void {
    std.debug.print("{s}{s}\n", .{ q.stripMarks(al, view.title) catch view.title, if (view.confirmed) " — orders given" else "" });
    printLines(al, view.situation, "  ") catch |err| showError(err);
    std.debug.print("  ROE {s}{s}\n", .{ @tagName(view.roe), if (view.roe_locked) " (set by integrated command)" else "" });
    for (view.lances) |l| std.debug.print("  lance {d}: {s}\n", .{ @intFromEnum(l.force), q.stripMarks(al, l.text) catch l.text });
    if (view.rush.len > 0) std.debug.print("  emergency resupply: {s}\n", .{q.stripMarks(al, view.rush) catch view.rush});
}

fn printResult(gs: *game.state.GameState, al: std.mem.Allocator, cmd: Command, r: game.commands.Result) !void {
    const text = try q.resultText(al, gs, cmd, r);
    std.debug.print("{s}\n", .{text});
    // REPL-only follow-up navigation: print the view most useful after this command.
    switch (cmd) {
        .create_commander => {
            printHqs(gs, al) catch |err| showError(err);
            printOffers(gs, al) catch |err| showError(err);
        },
        .refit_install, .refit_remove, .refit_clear, .refit_commit => printLab(gs, al, refitUnit(cmd).?) catch |err| showError(err),
        .complete_contract, .recall_company => printContracts(gs, al) catch |err| showError(err),
        .battle_order => |o| if (r.battle_pause != null) {
            if (try q.battlePhaseReport(al, gs, o.contract)) |view| printBattle(al, view) catch |err| showError(err);
        } else if (try q.battleReport(al, gs, r.battle_report)) |lines| {
            printLines(al, lines, "") catch |err| showError(err);
        },
        .found_hq, .link, .assign_company => printHqs(gs, al) catch |err| showError(err),
        .auto_assign => |co| printLines(al, q.companyRoster(al, gs, co) catch &.{}, "") catch |err| showError(err),
        .autostaff => |hq| printLines(al, q.hqRoster(al, gs, hq) catch &.{}, "") catch |err| showError(err),
        .buy_artillery => {
            const frows = q.artilleryFormationRows(al, gs) catch |err| {
                showError(err);
                return;
            };
            for (frows) |frow| {
                const plain = q.stripMarks(al, frow.text) catch |err| {
                    showError(err);
                    continue;
                };
                std.debug.print("{s}\n", .{plain});
            }
        },
        else => {},
    }
}

const ArtilleryArg = union(enum) { none, id: game.types.ArtilleryFormationId, usage };

fn parseArtilleryArg(toks: *std.mem.TokenIterator(u8, .scalar)) ArtilleryArg {
    const id_tok = toks.next() orelse return .none;
    const id_int = std.fmt.parseInt(u32, id_tok, 10) catch return .usage;
    if (toks.next() != null) return .usage;
    return .{ .id = @enumFromInt(id_int) };
}

/// A REPL view that could not be printed says why instead of stopping short.
fn showError(err: anyerror) void {
    std.debug.print("could not show that: {s}\n", .{game.cli.errorText(err)});
}

test "printLines: OOM propagates from stripMarks" {
    var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const lines = &[_][]const u8{"{g}line one"};
    try std.testing.expectError(error.OutOfMemory, printLines(fa.allocator(), lines, ""));
}

test "artillery REPL: malformed id → usage" {
    var toks = std.mem.tokenizeScalar(u8, "notanumber", ' ');
    try std.testing.expect(parseArtilleryArg(&toks) == .usage);
}

test "artillery REPL: trailing token → usage" {
    var toks = std.mem.tokenizeScalar(u8, "1 extra", ' ');
    try std.testing.expect(parseArtilleryArg(&toks) == .usage);
}

test "artillery REPL: unknown id dispatch → canonical refusal text" {
    var toks = std.mem.tokenizeScalar(u8, "999", ' ');
    const arg = parseArtilleryArg(&toks);
    try std.testing.expect(arg == .id);
    var session = try game.lobby.Session.fresh(std.testing.allocator, 0);
    defer session.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeArtilleryId(arena.allocator(), session.state(), arg.id, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "no artillery formation has that id") != null);
}

test "artillery REPL: valid id with formation → non-empty detail" {
    var session = try game.lobby.Session.fresh(std.testing.allocator, 0);
    defer session.close();
    const fid = try game.artillery_operations.fixtureForTest(session.state(), false);
    var id_buf: [16]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{@intFromEnum(fid)}) catch unreachable;
    var toks = std.mem.tokenizeScalar(u8, id_str, ' ');
    const arg = parseArtilleryArg(&toks);
    try std.testing.expect(arg == .id);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeArtilleryId(arena.allocator(), session.state(), arg.id, &w);
    try std.testing.expect(w.buffered().len > 0);
}
