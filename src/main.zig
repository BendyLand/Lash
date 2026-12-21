const std = @import("std");
const builtin = @import("builtin");

const handled_signals = [_]std.posix.SIG{
    .INT,
    .TERM,
    .HUP,
    .QUIT,
    .PIPE,
};

fn handledSignalMask() std.posix.sigset_t {
    var mask = std.posix.sigemptyset();
    for (handled_signals) |sig| {
        std.posix.sigaddset(&mask, sig);
    }
    return mask;
}

pub fn main(init: std.process.Init) !void {
    // Register terminating signal handlers so temporary scripts are cleaned up on exit.
    const act = std.posix.Sigaction{
        .handler = .{ .handler = signalHandler },
        .mask = handledSignalMask(),
        .flags = 0,
    };
    for (handled_signals) |sig| {
        var old_act: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &old_act);
        if ((old_act.flags & std.posix.SA.SIGINFO) == 0 and old_act.handler.handler == std.posix.SIG.IGN) {
            continue;
        }
        std.posix.sigaction(sig, &act, null);
    }
    const exit_code = blk: {
        const allocator = std.heap.page_allocator;
        // use other allocator to test for memory leaks:
        //
        // var gpa = std.heap.DebugAllocator(.{}){};
        // const allocator = gpa.allocator();
        // defer {
        //     // gpa.deinit() returns .ok or .leak
        //     if (gpa.deinit() == .ok) {
        //         std.debug.print("No leaks detected!\n", .{});
        //     }
        //     // NOTE: If it returns .leak, the GPA will automatically print
        //     // a detailed stack trace of the leaked memory
        // }
        break :blk try runMainStatus(allocator, init);
    };
    if (exit_code != 0) {
        std.process.exit(exit_code);
    }
}

var global_temp_path: std.atomic.Value(?[*:0]const u8) = .init(null);

fn signalHandler(sig: std.posix.SIG) callconv(.c) void {
    if (global_temp_path.swap(null, .acq_rel)) |path| {
        // unlink is async-signal-safe.
        _ = std.posix.system.unlink(path);
    }
    const exit_code: u8 = 128 +| @as(u8, @truncate(@intFromEnum(sig)));
    if (builtin.link_libc) {
        std.c._exit(exit_code);
    } else {
        std.process.exit(exit_code);
    }
}

pub const default_shell = "bash";

pub const ShellKind = enum {
    bash_like,
    posix_sh,
    fish,
    nu,
    mpsh,

    pub fn fromSpec(spec: []const u8) ShellKind {
        var it = std.mem.tokenizeAny(u8, spec, " \t");
        var tok = it.next() orelse return .bash_like;
        var base = std.fs.path.basename(tok);

        if (std.mem.eql(u8, base, "env")) {
            while (it.next()) |next_tok| {
                if (next_tok.len > 0 and next_tok[0] == '-') continue;
                if (std.mem.indexOfScalar(u8, next_tok, '=') != null) continue;
                tok = next_tok;
                base = std.fs.path.basename(tok);
                break;
            } else {
                return .bash_like;
            }
        }

        if (std.mem.endsWith(u8, base, ".exe")) {
            base = base[0 .. base.len - 4];
        }

        if (std.mem.eql(u8, base, "bash") or
            std.mem.eql(u8, base, "zsh") or
            std.mem.eql(u8, base, "ksh") or
            std.mem.eql(u8, base, "ksh93") or
            std.mem.eql(u8, base, "mksh") or
            std.mem.eql(u8, base, "oksh") or
            std.mem.eql(u8, base, "pdksh") or
            std.mem.eql(u8, base, "osh"))
        {
            return .bash_like;
        }
        if (std.mem.eql(u8, base, "fish")) {
            return .fish;
        }
        if (std.mem.eql(u8, base, "nu") or std.mem.eql(u8, base, "nushell")) {
            return .nu;
        }
        if (std.mem.eql(u8, base, "mpsh")) {
            return .mpsh;
        }
        return .posix_sh;
    }
};

pub const CliOptions = struct {
    shell: ?[]const u8 = null,
    positional: [4][]const u8 = .{ "", "", "", "" },
    positional_len: usize = 0,
    show_help: bool = false,
};

pub const CliParseError = error{
    MissingShellValue,
    EmptyShellValue,
    UnknownOption,
};

pub fn parseCliArgs(args: anytype) CliParseError!CliOptions {
    var opts: CliOptions = .{};
    var after_double_dash = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (!after_double_dash) {
            if (std.mem.eql(u8, arg, "--")) {
                after_double_dash = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
                opts.show_help = true;
                continue;
            }
            if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--shell")) {
                if (i + 1 >= args.len) return error.MissingShellValue;
                i += 1;
                const val = std.mem.trim(u8, @as([]const u8, args[i]), " \t");
                if (val.len == 0) return error.EmptyShellValue;
                opts.shell = val;
                continue;
            }
            if (std.mem.startsWith(u8, arg, "--shell=")) {
                const val = std.mem.trim(u8, arg["--shell=".len..], " \t");
                if (val.len == 0) return error.EmptyShellValue;
                opts.shell = val;
                continue;
            }
            if (arg.len > 2 and std.mem.startsWith(u8, arg, "-s")) {
                const val = std.mem.trim(u8, arg[2..], " \t");
                if (val.len == 0) return error.EmptyShellValue;
                opts.shell = val;
                continue;
            }
            if (arg.len > 1 and arg[0] == '-') {
                return error.UnknownOption;
            }
        }
        if (opts.positional_len < opts.positional.len) {
            opts.positional[opts.positional_len] = arg;
            opts.positional_len += 1;
        }
    }
    return opts;
}

pub fn resolveShell(
    cli_shell: ?[]const u8,
    lashfile_shell: ?[]const u8,
    env_shell: ?[]const u8,
) []const u8 {
    if (cli_shell) |s| {
        const trimmed = std.mem.trim(u8, s, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    if (lashfile_shell) |s| {
        const trimmed = std.mem.trim(u8, s, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    if (env_shell) |s| {
        const trimmed = std.mem.trim(u8, s, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    return default_shell;
}

pub fn parseLashShellLine(raw_line: []const u8) ?[]const u8 {
    if (raw_line.len == 0 or std.ascii.isWhitespace(raw_line[0])) return null;
    var line = std.mem.trimEnd(u8, raw_line, "\r");
    if (hasKeywordPrefix(line, "export")) {
        line = std.mem.trimStart(u8, line["export".len..], " \t");
    } else if (std.mem.startsWith(u8, line, "$env.")) {
        line = line["$env.".len..];
    } else if (line.len > 0 and line[0] == '$') {
        line = line[1..];
    }
    if (!std.mem.startsWith(u8, line, "LASH_SHELL")) return null;
    var rest = std.mem.trimStart(u8, line["LASH_SHELL".len..], " \t");
    if (rest.len == 0 or rest[0] != '=') return null;
    if (rest.len > 1 and rest[1] == '=') return null;
    rest = std.mem.trimStart(u8, rest[1..], " \t");
    if (rest.len == 0) return "";

    if (rest[0] == '"' or rest[0] == '\'') {
        const quote = rest[0];
        var i: usize = 1;
        while (i < rest.len) : (i += 1) {
            if (quote == '"' and rest[i] == '\\' and i + 1 < rest.len) {
                i += 1;
                continue;
            }
            if (rest[i] == quote) {
                const inner = std.mem.trim(u8, rest[1..i], " \t");
                const trailing = std.mem.trimStart(u8, rest[i + 1 ..], " \t");
                if (trailing.len == 0 or trailing[0] == '#') {
                    return inner;
                }
                return null;
            }
        }
        return null;
    }

    var end: usize = 0;
    while (end < rest.len) : (end += 1) {
        if (rest[end] == '#' and (end == 0 or std.ascii.isWhitespace(rest[end - 1]))) {
            break;
        }
    }
    return std.mem.trim(u8, rest[0..end], " \t");
}

pub fn extractLashfileShell(input: []const u8) ?[]const u8 {
    var result: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        const line_no_cr = std.mem.trimEnd(u8, line, "\r");
        const trimmed = std.mem.trim(u8, line_no_cr, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (std.ascii.isWhitespace(line_no_cr[0])) break;

        if (parseLashShellLine(line_no_cr)) |val| {
            if (val.len > 0) result = val;
            continue;
        }

        // Stop scanning once we hit the first section header.
        if (trimmed.len > 1 and trimmed[trimmed.len - 1] == ':' and std.mem.indexOfScalar(u8, trimmed, '=') == null) {
            break;
        }
    }
    return result;
}

pub fn runMain(allocator: std.mem.Allocator, init: std.process.Init) !void {
    const exit_code = try runMainStatus(allocator, init);
    if (exit_code != 0) {
        std.process.exit(exit_code);
    }
}

pub fn runMainStatus(allocator: std.mem.Allocator, init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    defer init.arena.allocator().free(args);

    const cli_opts = parseCliArgs(args) catch |err| {
        switch (err) {
            error.MissingShellValue => std.debug.print("Error: Missing shell value after -s/--shell.\n\n", .{}),
            error.EmptyShellValue => std.debug.print("Error: Shell value cannot be empty.\n\n", .{}),
            error.UnknownOption => std.debug.print("Error: Unknown command-line option.\n\n", .{}),
        }
        printHelp();
        return 1;
    };

    if (cli_opts.show_help or cli_opts.positional_len == 0 or std.mem.eql(u8, cli_opts.positional[0], "help")) {
        printHelp();
        return 0;
    } else if (std.mem.eql(u8, cli_opts.positional[0], "completions")) {
        try printCompletionScript(init);
        return 0;
    }

    const file = std.Io.Dir.cwd().openFile(init.io, "lashfile", .{}) catch |err| {
        std.debug.print("Unable to open file: {any}\n", .{err});
        return 1;
    };
    defer file.close(init.io);
    const contents = std.Io.Dir.cwd().readFileAlloc(init.io, "lashfile", allocator, std.Io.Limit.limited(1024 * 1024 * 10)) catch |err| {
        std.debug.print("Unable to read file: {any}\n", .{err});
        return 1;
    };
    defer allocator.free(contents);

    const lashfile_shell = extractLashfileShell(contents);
    const env_shell = init.environ_map.get("LASH_SHELL");
    const effective_shell = resolveShell(cli_opts.shell, lashfile_shell, env_shell);
    const shell_kind = ShellKind.fromSpec(effective_shell);

    const segments = try splitAtIndentedLinesForShell(allocator, shell_kind, contents);
    defer allocator.free(segments);
    var parsed = try parseLashfileForShell(allocator, shell_kind, segments);
    defer parsed.deinit(allocator);

    const target = cli_opts.positional[0];
    if (std.mem.eql(u8, target, "sections")) {
        var it = parsed.sections.iterator();
        while (it.next()) |entry| {
            try println(init, entry.key_ptr.*);
        }
        return 0;
    } else if (std.mem.eql(u8, target, "globals")) {
        for (parsed.globals.keys()) |key| {
            try println(init, key);
        }
        return 0;
    } else if (std.mem.eql(u8, target, "print")) {
        const print_name = if (cli_opts.positional_len >= 2) cli_opts.positional[1] else null;
        return try printTargetNameStatus(init, print_name, parsed);
    }

    return try executeParsedTarget(allocator, init.io, effective_shell, shell_kind, parsed, target);
}

pub fn executeParsedTarget(
    allocator: std.mem.Allocator,
    io: std.Io,
    effective_shell: []const u8,
    shell_kind: ShellKind,
    parsed: ParsedLashfile,
    target: []const u8,
) !u8 {
    if (parsed.sections.get(target)) |cmd| {
        const shell_file = constructShellFileForShell(allocator, effective_shell, cmd) catch |err| {
            std.debug.print("Error constructing shell file: {any}\n", .{err});
            return 1;
        };
        defer allocator.free(shell_file);
        var temp = try TempFile.create(allocator, io, shell_file);
        const exit_code: u8 = blk: {
            defer temp.delete(io) catch |err| {
                std.debug.print("Warning: Failed to delete temp file: {any}\n", .{err});
            };
            break :blk runShellFileForShell(allocator, io, effective_shell, temp.path) catch |err| {
                std.debug.print("Unable to execute shell '{s}': {any}\n", .{ effective_shell, err });
                break :blk 1;
            };
        };
        return exit_code;
    } else if (parsed.globals.get(target)) |var_def| {
        const body = constructGlobalPrintBodyForShell(allocator, shell_kind, parsed.globals_script, target, var_def) catch |err| {
            std.debug.print("Error constructing shell file: {any}\n", .{err});
            return 1;
        };
        defer allocator.free(body);
        const shell_file = constructShellFileForShell(allocator, effective_shell, body) catch |err| {
            std.debug.print("Error constructing shell file: {any}\n", .{err});
            return 1;
        };
        defer allocator.free(shell_file);
        var temp = try TempFile.create(allocator, io, shell_file);
        const exit_code: u8 = blk: {
            defer temp.delete(io) catch |err| {
                std.debug.print("Warning: Failed to delete temp file: {any}\n", .{err});
            };
            break :blk runShellFileForShell(allocator, io, effective_shell, temp.path) catch |err| {
                std.debug.print("Unable to execute shell '{s}': {any}\n", .{ effective_shell, err });
                break :blk 1;
            };
        };
        return exit_code;
    } else {
        std.debug.print("Section or global '{s}' not found.\n", .{target});
        return 1;
    }
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentContinue(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isNuIdentContinue(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn isSimpleAssignment(line: []const u8) bool {
    if (line.len == 0 or !isIdentStart(line[0])) return false;
    var i: usize = 1;
    while (i < line.len and isIdentContinue(line[i])) : (i += 1) {}
    if (i < line.len and line[i] == '[') {
        i += 1;
        var depth: usize = 1;
        while (i < line.len and depth > 0) : (i += 1) {
            if (line[i] == '[') depth += 1 else if (line[i] == ']') depth -= 1;
        }
        if (depth != 0) return false;
    }
    if (i < line.len and line[i] == '=') return true;
    if (i + 1 < line.len and line[i] == '+' and line[i + 1] == '=') return true;
    return false;
}

fn hasKeywordPrefix(line: []const u8, kw: []const u8) bool {
    return std.mem.startsWith(u8, line, kw) and
        line.len > kw.len and
        (line[kw.len] == ' ' or line[kw.len] == '\t');
}

pub fn isBashVarAssignment(line: []const u8) bool {
    if (line.len == 0 or std.ascii.isWhitespace(line[0])) return false;
    if (isSimpleAssignment(line)) return true;
    return hasKeywordPrefix(line, "export") or
        hasKeywordPrefix(line, "readonly") or
        hasKeywordPrefix(line, "declare") or
        hasKeywordPrefix(line, "typeset");
}

pub fn parseFishSetVarName(raw_line: []const u8) ?[]const u8 {
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    if (line.len == 0 or std.ascii.isWhitespace(line[0])) return null;
    if (!hasKeywordPrefix(line, "set")) return null;

    var pos: usize = "set".len;
    var end_of_opts = false;

    while (pos < line.len) {
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        if (pos >= line.len or line[pos] == '#' or line[pos] == ';') break;
        if (line[pos] == '\\' and pos + 1 == line.len) break;

        const tok_start = pos;
        var in_single = false;
        var in_double = false;
        var escaped = false;

        while (pos < line.len) : (pos += 1) {
            const c = line[pos];
            if (in_single) {
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (c == '\\' and pos + 1 < line.len and (line[pos + 1] == '\'' or line[pos + 1] == '\\')) {
                    escaped = true;
                    continue;
                }
                if (c == '\'') in_single = false;
                continue;
            }
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (in_double) {
                if (c == '"') in_double = false;
                continue;
            }
            if (c == '\'') {
                in_single = true;
            } else if (c == '"') {
                in_double = true;
            } else if (c == ' ' or c == '\t' or c == '#' or c == ';' or c == '(') {
                break;
            }
        }

        const tok = line[tok_start..pos];
        if (tok.len == 0) break;

        if (!end_of_opts and std.mem.eql(u8, tok, "--")) {
            end_of_opts = true;
            continue;
        }
        if (!end_of_opts and tok.len > 1 and tok[0] == '-') {
            if (tok[1] == '-') {
                if (std.mem.eql(u8, tok, "--query") or
                    std.mem.eql(u8, tok, "--erase") or
                    std.mem.eql(u8, tok, "--names") or
                    std.mem.eql(u8, tok, "--show") or
                    std.mem.eql(u8, tok, "--help") or
                    std.mem.eql(u8, tok, "--version"))
                {
                    return null;
                }
            } else {
                for (tok[1..]) |ch| {
                    if (ch == 'q' or ch == 'e' or ch == 'n' or ch == 'S' or ch == 'h' or ch == 'v') {
                        return null;
                    }
                }
            }
            continue;
        }

        if (!isIdentStart(tok[0])) return null;
        var k: usize = 1;
        while (k < tok.len and isIdentContinue(tok[k])) : (k += 1) {}
        if (k == tok.len or tok[k] == '[') {
            return tok[0..k];
        }
        return null;
    }
    return null;
}

pub const NuVarInfo = struct {
    name: []const u8,
    is_env: bool,
};

pub fn parseNuVarAssignment(raw_line: []const u8) ?NuVarInfo {
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    if (line.len == 0 or std.ascii.isWhitespace(line[0])) return null;

    if (std.mem.startsWith(u8, line, "$env.")) {
        const start = "$env.".len;
        if (start >= line.len or !isIdentStart(line[start])) return null;
        var end = start + 1;
        while (end < line.len and isNuIdentContinue(line[end])) : (end += 1) {}
        const rest = std.mem.trimStart(u8, line[end..], " \t");
        if (rest.len > 0 and rest[0] == '=' and (rest.len == 1 or rest[1] != '=')) {
            return .{ .name = line[start..end], .is_env = true };
        }
        if (rest.len > 1 and rest[0] == '+' and rest[1] == '=') {
            return .{ .name = line[start..end], .is_env = true };
        }
        return null;
    }

    const kw_len: usize = if (hasKeywordPrefix(line, "let") or hasKeywordPrefix(line, "mut"))
        3
    else if (hasKeywordPrefix(line, "const"))
        5
    else
        return null;

    var pos = kw_len;
    while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
    if (pos < line.len and line[pos] == '$') pos += 1;
    if (pos >= line.len or !isIdentStart(line[pos])) return null;

    var end = pos + 1;
    while (end < line.len and isNuIdentContinue(line[end])) : (end += 1) {}
    const name = line[pos..end];

    var i = end;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}

    if (i < line.len and line[i] == ':') {
        i += 1;
        var angle_depth: usize = 0;
        var bracket_depth: usize = 0;
        var brace_depth: usize = 0;
        var paren_depth: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (angle_depth == 0 and bracket_depth == 0 and brace_depth == 0 and paren_depth == 0) {
                if (c == '=') break;
                if (c == '#' and (i == 0 or std.ascii.isWhitespace(line[i - 1]))) return null;
            }
            switch (c) {
                '<' => angle_depth += 1,
                '>' => if (angle_depth > 0) {
                    angle_depth -= 1;
                },
                '[' => bracket_depth += 1,
                ']' => if (bracket_depth > 0) {
                    bracket_depth -= 1;
                },
                '{' => brace_depth += 1,
                '}' => if (brace_depth > 0) {
                    brace_depth -= 1;
                },
                '(' => paren_depth += 1,
                ')' => if (paren_depth > 0) {
                    paren_depth -= 1;
                },
                else => {},
            }
        }
    }

    if (i < line.len and line[i] == '=' and (i + 1 >= line.len or line[i + 1] != '=')) {
        return .{ .name = name, .is_env = false };
    }
    return null;
}

pub const MpshVarInfo = struct {
    name: []const u8,
    is_env: bool,
};

pub fn parseMpshVarAssignment(raw_line: []const u8) ?MpshVarInfo {
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    if (line.len == 0 or std.ascii.isWhitespace(line[0])) return null;

    var is_env = false;
    var start: usize = 0;
    if (line[0] == '$') {
        is_env = true;
        start = 1;
    }
    if (start >= line.len or !isIdentStart(line[start])) return null;

    var end = start + 1;
    while (end < line.len and isIdentContinue(line[end])) : (end += 1) {}
    const name = line[start..end];

    var i = end;
    var has_subscript = false;
    if (!is_env and i < line.len and line[i] == '[') {
        has_subscript = true;
        i += 1;
        var depth: usize = 1;
        while (i < line.len and depth > 0) : (i += 1) {
            if (line[i] == '[') depth += 1 else if (line[i] == ']') depth -= 1;
        }
        if (depth != 0) return null;
    }

    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}

    if (!is_env and !has_subscript and i < line.len and line[i] == ':') {
        i += 1;
        var bracket_depth: usize = 0;
        var brace_depth: usize = 0;
        var paren_depth: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (bracket_depth == 0 and brace_depth == 0 and paren_depth == 0) {
                if (c == '=') break;
                if (c == '#') return null;
            }
            switch (c) {
                '[' => bracket_depth += 1,
                ']' => if (bracket_depth > 0) {
                    bracket_depth -= 1;
                },
                '{' => brace_depth += 1,
                '}' => if (brace_depth > 0) {
                    brace_depth -= 1;
                },
                '(' => paren_depth += 1,
                ')' => if (paren_depth > 0) {
                    paren_depth -= 1;
                },
                else => {},
            }
        }
        if (i < line.len and line[i] == '=' and (i + 1 >= line.len or line[i + 1] != '=')) {
            return .{ .name = name, .is_env = false };
        }
        return null;
    }

    if (i < line.len and line[i] == '=' and (i + 1 >= line.len or line[i + 1] != '=')) {
        return .{ .name = name, .is_env = is_env };
    }
    if (i + 1 < line.len and line[i] == '+' and line[i + 1] == '=') {
        return .{ .name = name, .is_env = is_env };
    }
    return null;
}

pub fn isVarAssignmentForShell(shell_kind: ShellKind, line: []const u8) bool {
    if (line.len == 0 or std.ascii.isWhitespace(line[0])) return false;
    if (parseLashShellLine(line) != null) return false;
    return switch (shell_kind) {
        .bash_like => isBashVarAssignment(line),
        .posix_sh => isSimpleAssignment(line) or hasKeywordPrefix(line, "export") or hasKeywordPrefix(line, "readonly"),
        .fish => parseFishSetVarName(line) != null or hasKeywordPrefix(line, "export"),
        .nu => parseNuVarAssignment(line) != null,
        .mpsh => parseMpshVarAssignment(line) != null,
    };
}

pub fn isSectionHeaderForShell(shell_kind: ShellKind, line: []const u8) bool {
    if (line.len == 0 or std.ascii.isWhitespace(line[0]) or line[0] == '#') return false;
    if (parseLashShellLine(line) != null) return false;
    if (isVarAssignmentForShell(shell_kind, line)) return false;
    const trimmed = std.mem.trimEnd(u8, line, " \t\r");
    return trimmed.len > 1 and trimmed[trimmed.len - 1] == ':';
}

pub fn isSectionHeader(line: []const u8) bool {
    return isSectionHeaderForShell(.bash_like, line);
}

const BashMultilineState = struct {
    const Context = enum {
        double_quote,
        paren,
        backtick,
    };

    in_single_quote: bool = false,
    in_dollar_single_quote: bool = false,
    escaped_newline: bool = false,
    stack: [64]Context = undefined,
    stack_len: usize = 0,

    fn push(self: *BashMultilineState, ctx: Context) void {
        if (self.stack_len < self.stack.len) {
            self.stack[self.stack_len] = ctx;
            self.stack_len += 1;
        }
    }

    fn top(self: *const BashMultilineState) ?Context {
        if (self.stack_len == 0) return null;
        return self.stack[self.stack_len - 1];
    }

    fn pop(self: *BashMultilineState) void {
        if (self.stack_len > 0) {
            self.stack_len -= 1;
        }
    }

    pub fn feedLine(self: *BashMultilineState, raw_line: []const u8) void {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        var escaped = false;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (self.in_single_quote) {
                if (c == '\'') self.in_single_quote = false;
                continue;
            }
            if (self.in_dollar_single_quote) {
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (c == '\\') {
                    escaped = true;
                    continue;
                }
                if (c == '\'') self.in_dollar_single_quote = false;
                continue;
            }
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }

            if (self.top()) |ctx| {
                switch (ctx) {
                    .double_quote => {
                        if (c == '"') {
                            self.pop();
                        } else if (c == '`') {
                            self.push(.backtick);
                        } else if (c == '$' and i + 1 < line.len and line[i + 1] == '(') {
                            self.push(.paren);
                            i += 1;
                        }
                        continue;
                    },
                    .backtick => {
                        if (c == '`') self.pop();
                        continue;
                    },
                    .paren => {},
                }
            }

            if (c == '#' and (i == 0 or std.ascii.isWhitespace(line[i - 1]) or line[i - 1] == '(' or line[i - 1] == ';')) {
                break;
            }
            if (c == '$' and i + 1 < line.len and line[i + 1] == '\'') {
                self.in_dollar_single_quote = true;
                i += 1;
            } else if (c == '\'') {
                self.in_single_quote = true;
            } else if (c == '"') {
                self.push(.double_quote);
            } else if (c == '`') {
                self.push(.backtick);
            } else if (c == '$' and i + 1 < line.len and line[i + 1] == '(') {
                self.push(.paren);
                i += 1;
            } else if (c == '(') {
                self.push(.paren);
            } else if (c == ')' and self.top() == .paren) {
                self.pop();
            }
        }
        self.escaped_newline = escaped and !self.in_single_quote and !self.in_dollar_single_quote;
    }

    pub fn continues(self: *const BashMultilineState) bool {
        return self.in_single_quote or self.in_dollar_single_quote or self.stack_len > 0 or self.escaped_newline;
    }
};

const FishMultilineState = struct {
    in_single_quote: bool = false,
    in_double_quote: bool = false,
    paren_depth: usize = 0,
    escaped_newline: bool = false,

    pub fn feedLine(self: *FishMultilineState, raw_line: []const u8) void {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        var escaped = false;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (self.in_single_quote) {
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (c == '\\' and i + 1 < line.len and (line[i + 1] == '\'' or line[i + 1] == '\\')) {
                    escaped = true;
                    continue;
                }
                if (c == '\'') self.in_single_quote = false;
                continue;
            }
            if (self.in_double_quote) {
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (c == '\\') {
                    escaped = true;
                    continue;
                }
                if (c == '"') self.in_double_quote = false;
                continue;
            }
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (c == '#' and (i == 0 or std.ascii.isWhitespace(line[i - 1]) or line[i - 1] == '(' or line[i - 1] == ';')) {
                break;
            }
            if (c == '\'') {
                self.in_single_quote = true;
            } else if (c == '"') {
                self.in_double_quote = true;
            } else if (c == '(') {
                self.paren_depth += 1;
            } else if (c == ')' and self.paren_depth > 0) {
                self.paren_depth -= 1;
            }
        }
        self.escaped_newline = escaped and !self.in_single_quote;
    }

    pub fn continues(self: *const FishMultilineState) bool {
        return self.in_single_quote or self.in_double_quote or self.paren_depth > 0 or self.escaped_newline;
    }
};

const NuMultilineState = struct {
    const Delim = enum { paren, bracket, brace };

    in_single_quote: bool = false,
    in_double_quote: bool = false,
    in_backtick: bool = false,
    escaped_newline: bool = false,
    stack: [64]Delim = undefined,
    stack_len: usize = 0,

    fn push(self: *NuMultilineState, d: Delim) void {
        if (self.stack_len < self.stack.len) {
            self.stack[self.stack_len] = d;
            self.stack_len += 1;
        }
    }

    fn popMatching(self: *NuMultilineState, d: Delim) void {
        if (self.stack_len > 0 and self.stack[self.stack_len - 1] == d) {
            self.stack_len -= 1;
        }
    }

    pub fn feedLine(self: *NuMultilineState, raw_line: []const u8) void {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        var escaped = false;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (self.in_single_quote) {
                if (c == '\'') self.in_single_quote = false;
                continue;
            }
            if (self.in_backtick) {
                if (c == '`') self.in_backtick = false;
                continue;
            }
            if (self.in_double_quote) {
                if (escaped) {
                    escaped = false;
                    continue;
                }
                if (c == '\\') {
                    escaped = true;
                    continue;
                }
                if (c == '"') self.in_double_quote = false;
                continue;
            }
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (c == '#' and (i == 0 or std.ascii.isWhitespace(line[i - 1]) or line[i - 1] == '(' or line[i - 1] == '[' or line[i - 1] == '{' or line[i - 1] == ';')) {
                break;
            }
            switch (c) {
                '\'' => self.in_single_quote = true,
                '`' => self.in_backtick = true,
                '"' => self.in_double_quote = true,
                '(' => self.push(.paren),
                ')' => self.popMatching(.paren),
                '[' => self.push(.bracket),
                ']' => self.popMatching(.bracket),
                '{' => self.push(.brace),
                '}' => self.popMatching(.brace),
                else => {},
            }
        }
        self.escaped_newline = escaped and !self.in_single_quote and !self.in_backtick;
    }

    pub fn continues(self: *const NuMultilineState) bool {
        return self.in_single_quote or self.in_double_quote or self.in_backtick or self.stack_len > 0 or self.escaped_newline;
    }
};

const MpshMultilineState = struct {
    const Delim = enum { paren, bracket, brace };
    const Quote = enum { none, single, double, triple_single, triple_double };

    quote: Quote = .none,
    escaped_newline: bool = false,
    stack: [64]Delim = undefined,
    stack_len: usize = 0,

    fn push(self: *MpshMultilineState, d: Delim) void {
        if (self.stack_len < self.stack.len) {
            self.stack[self.stack_len] = d;
            self.stack_len += 1;
        }
    }

    fn popMatching(self: *MpshMultilineState, d: Delim) void {
        if (self.stack_len > 0 and self.stack[self.stack_len - 1] == d) {
            self.stack_len -= 1;
        }
    }

    pub fn feedLine(self: *MpshMultilineState, raw_line: []const u8) void {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        var escaped = false;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            switch (self.quote) {
                .single => {
                    if (escaped) {
                        escaped = false;
                        continue;
                    }
                    if (c == '\\') {
                        escaped = true;
                        continue;
                    }
                    if (c == '\'') self.quote = .none;
                    continue;
                },
                .double => {
                    if (escaped) {
                        escaped = false;
                        continue;
                    }
                    if (c == '\\') {
                        escaped = true;
                        continue;
                    }
                    if (c == '"') self.quote = .none;
                    continue;
                },
                .triple_single => {
                    if (escaped) {
                        escaped = false;
                        continue;
                    }
                    if (c == '\\') {
                        escaped = true;
                        continue;
                    }
                    if (c == '\'' and i + 2 < line.len and line[i + 1] == '\'' and line[i + 2] == '\'') {
                        self.quote = .none;
                        i += 2;
                    }
                    continue;
                },
                .triple_double => {
                    if (escaped) {
                        escaped = false;
                        continue;
                    }
                    if (c == '\\') {
                        escaped = true;
                        continue;
                    }
                    if (c == '"' and i + 2 < line.len and line[i + 1] == '"' and line[i + 2] == '"') {
                        self.quote = .none;
                        i += 2;
                    }
                    continue;
                },
                .none => {},
            }

            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (c == '#') {
                break;
            }
            if (c == '\'' and i + 2 < line.len and line[i + 1] == '\'' and line[i + 2] == '\'') {
                self.quote = .triple_single;
                i += 2;
            } else if (c == '"' and i + 2 < line.len and line[i + 1] == '"' and line[i + 2] == '"') {
                self.quote = .triple_double;
                i += 2;
            } else if (c == '\'') {
                self.quote = .single;
            } else if (c == '"') {
                self.quote = .double;
            } else switch (c) {
                '(' => self.push(.paren),
                ')' => self.popMatching(.paren),
                '[' => self.push(.bracket),
                ']' => self.popMatching(.bracket),
                '{' => self.push(.brace),
                '}' => self.popMatching(.brace),
                else => {},
            }
        }
        self.escaped_newline = switch (self.quote) {
            .none, .single, .double => escaped,
            .triple_single, .triple_double => false,
        };
        if ((self.quote == .single or self.quote == .double) and !escaped) {
            self.quote = .none;
        }
    }

    pub fn continues(self: *const MpshMultilineState) bool {
        return self.quote != .none or self.stack_len > 0 or self.escaped_newline;
    }
};

const ShellMultilineState = union(enum) {
    bash: BashMultilineState,
    fish: FishMultilineState,
    nu: NuMultilineState,
    mpsh: MpshMultilineState,

    pub fn init(shell_kind: ShellKind) ShellMultilineState {
        return switch (shell_kind) {
            .bash_like, .posix_sh => .{ .bash = .{} },
            .fish => .{ .fish = .{} },
            .nu => .{ .nu = .{} },
            .mpsh => .{ .mpsh = .{} },
        };
    }

    pub fn feedLine(self: *ShellMultilineState, raw_line: []const u8) void {
        switch (self.*) {
            .bash => |*s| s.feedLine(raw_line),
            .fish => |*s| s.feedLine(raw_line),
            .nu => |*s| s.feedLine(raw_line),
            .mpsh => |*s| s.feedLine(raw_line),
        }
    }

    pub fn continues(self: *const ShellMultilineState) bool {
        return switch (self.*) {
            .bash => |*s| s.continues(),
            .fish => |*s| s.continues(),
            .nu => |*s| s.continues(),
            .mpsh => |*s| s.continues(),
        };
    }
};

pub fn splitAtIndentedLines(allocator: std.mem.Allocator, input: []const u8) ![]const []const u8 {
    return splitAtIndentedLinesForShell(allocator, .bash_like, input);
}

pub fn splitAtIndentedLinesForShell(
    allocator: std.mem.Allocator,
    shell_kind: ShellKind,
    input: []const u8,
) ![]const []const u8 {
    const BlockKind = enum {
        none,
        section,
        global_var,
    };

    var parts: std.ArrayList([]const u8) = .empty;
    errdefer parts.deinit(allocator);

    var state: BlockKind = .none;
    var block_start: usize = 0;
    var block_end: usize = 0;
    var multiline = ShellMultilineState.init(shell_kind);

    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        const line_start = @intFromPtr(line.ptr) - @intFromPtr(input.ptr);
        const line_no_cr = std.mem.trimEnd(u8, line, "\r");
        const line_end = line_start + line_no_cr.len;

        if (state == .global_var) {
            multiline.feedLine(line_no_cr);
            block_end = line_end;
            if (!multiline.continues()) {
                try parts.append(allocator, input[block_start..block_end]);
                state = .none;
            }
            continue;
        }

        const is_blank = std.mem.trim(u8, line_no_cr, " \t").len == 0;

        if (state == .section) {
            if (is_blank) {
                continue;
            }
            if (std.ascii.isWhitespace(line_no_cr[0])) {
                block_end = line_end;
                continue;
            }
            try parts.append(allocator, input[block_start..block_end]);
            state = .none;
        }

        if (is_blank or std.ascii.isWhitespace(line_no_cr[0]) or line_no_cr[0] == '#') {
            continue;
        }

        if (parseLashShellLine(line_no_cr) != null) {
            continue;
        }

        if (isVarAssignmentForShell(shell_kind, line_no_cr)) {
            multiline = ShellMultilineState.init(shell_kind);
            multiline.feedLine(line_no_cr);
            if (multiline.continues()) {
                state = .global_var;
                block_start = line_start;
                block_end = line_end;
            } else {
                try parts.append(allocator, input[line_start..line_end]);
            }
        } else if (isSectionHeaderForShell(shell_kind, line_no_cr)) {
            state = .section;
            block_start = line_start;
            block_end = line_end;
        }
    }

    if (state != .none) {
        try parts.append(allocator, input[block_start..block_end]);
    }

    return try parts.toOwnedSlice(allocator);
}

pub const ParsedLashfile = struct {
    sections: std.StringHashMap([]const u8),
    globals: std.StringArrayHashMapUnmanaged([]const u8),
    globals_script: []const u8,

    pub fn deinit(self: *ParsedLashfile, allocator: std.mem.Allocator) void {
        freeMap(allocator, &self.sections);
        var it = self.globals.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.globals.deinit(allocator);
        allocator.free(self.globals_script);
    }
};

pub fn extractGlobalVarNames(
    allocator: std.mem.Allocator,
    raw_line: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    const line = std.mem.trimEnd(u8, raw_line, "\r");
    if (isSimpleAssignment(line)) {
        var i: usize = 1;
        while (i < line.len and isIdentContinue(line[i])) : (i += 1) {}
        try out.append(allocator, line[0..i]);
        return;
    }

    const keywords = [_][]const u8{ "export", "readonly", "declare", "typeset" };
    var pos: usize = 0;
    for (keywords) |kw| {
        if (hasKeywordPrefix(line, kw)) {
            pos = kw.len;
            break;
        }
    }
    if (pos == 0) return;

    while (pos < line.len) {
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t')) : (pos += 1) {}
        if (pos >= line.len or line[pos] == '#' or line[pos] == ';') break;

        const tok_start = pos;
        var in_single = false;
        var in_double = false;
        var escaped = false;
        var hit_paren = false;

        while (pos < line.len) : (pos += 1) {
            const c = line[pos];
            if (in_single) {
                if (c == '\'') in_single = false;
                continue;
            }
            if (escaped) {
                escaped = false;
                continue;
            }
            if (c == '\\') {
                escaped = true;
                continue;
            }
            if (in_double) {
                if (c == '"') in_double = false;
                continue;
            }
            if (c == '\'') {
                in_single = true;
            } else if (c == '"') {
                in_double = true;
            } else if (c == '(') {
                hit_paren = true;
                pos += 1;
                break;
            } else if (c == ' ' or c == '\t' or c == '#' or c == ';') {
                break;
            }
        }

        const tok = line[tok_start..pos];
        if (tok.len == 0) break;
        if (tok[0] == '-' or tok[0] == '+') {
            if (hit_paren) break;
            continue;
        }
        if (isIdentStart(tok[0])) {
            var k: usize = 1;
            while (k < tok.len and isIdentContinue(tok[k])) : (k += 1) {}
            if (k == tok.len or tok[k] == '=' or tok[k] == '[' or (k + 1 < tok.len and tok[k] == '+' and tok[k + 1] == '=')) {
                try out.append(allocator, tok[0..k]);
            }
        }
        if (hit_paren) break;
    }
}

pub fn extractGlobalVarNamesForShell(
    allocator: std.mem.Allocator,
    shell_kind: ShellKind,
    raw_line: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    switch (shell_kind) {
        .bash_like, .posix_sh => try extractGlobalVarNames(allocator, raw_line, out),
        .fish => {
            if (parseFishSetVarName(raw_line)) |name| {
                try out.append(allocator, name);
            } else {
                try extractGlobalVarNames(allocator, raw_line, out);
            }
        },
        .nu => {
            if (parseNuVarAssignment(raw_line)) |info| {
                try out.append(allocator, info.name);
            }
        },
        .mpsh => {
            if (parseMpshVarAssignment(raw_line)) |info| {
                try out.append(allocator, info.name);
            }
        },
    }
}

pub fn parseLashfile(
    allocator: std.mem.Allocator,
    segments: []const []const u8,
) !ParsedLashfile {
    return parseLashfileForShell(allocator, .bash_like, segments);
}

pub fn parseLashfileForShell(
    allocator: std.mem.Allocator,
    shell_kind: ShellKind,
    segments: []const []const u8,
) !ParsedLashfile {
    var map = std.StringHashMap([]const u8).init(allocator);
    errdefer freeMap(allocator, &map);

    var globals_map: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    errdefer {
        var it = globals_map.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        globals_map.deinit(allocator);
    }

    var globals: std.ArrayList([]const u8) = .empty;
    defer {
        for (globals.items) |g| allocator.free(g);
        globals.deinit(allocator);
    }

    const RawSection = struct {
        key_slice: []const u8,
        body: []const u8,
    };
    var raw_sections: std.ArrayList(RawSection) = .empty;
    defer {
        for (raw_sections.items) |sec| allocator.free(sec.body);
        raw_sections.deinit(allocator);
    }

    for (segments) |segment| {
        const trimmed_seg = std.mem.trim(u8, segment, "\n\r");
        if (trimmed_seg.len == 0) continue;

        var line_it = std.mem.splitScalar(u8, trimmed_seg, '\n');
        const first_line = line_it.first();

        if (isSectionHeaderForShell(shell_kind, first_line)) {
            const header_trimmed = std.mem.trimEnd(u8, first_line, " \t\r");
            const key_slice = header_trimmed[0 .. header_trimmed.len - 1];
            const rest_start = trimmed_seg[first_line.len..];
            const value_slice = trimLeadingBlankLines(rest_start);
            const stripped = try stripCommonIndent(allocator, value_slice);
            errdefer allocator.free(stripped);
            try raw_sections.append(allocator, .{
                .key_slice = key_slice,
                .body = stripped,
            });
        } else if (isVarAssignmentForShell(shell_kind, first_line)) {
            const normalized = try stripCarriageReturns(allocator, trimmed_seg);
            errdefer allocator.free(normalized);
            try globals.append(allocator, normalized);

            var names: std.ArrayList([]const u8) = .empty;
            defer names.deinit(allocator);
            try extractGlobalVarNamesForShell(allocator, shell_kind, first_line, &names);
            for (names.items) |name| {
                if (globals_map.getPtr(name)) |existing| {
                    const combined = try std.mem.join(allocator, "\n", &.{ existing.*, normalized });
                    allocator.free(existing.*);
                    existing.* = combined;
                } else {
                    const key_copy = try allocator.dupe(u8, name);
                    errdefer allocator.free(key_copy);
                    const val_copy = try allocator.dupe(u8, normalized);
                    errdefer allocator.free(val_copy);
                    try globals_map.put(allocator, key_copy, val_copy);
                }
            }
        }
    }

    const globals_text = try std.mem.join(allocator, "\n", globals.items);
    errdefer allocator.free(globals_text);

    for (raw_sections.items) |sec| {
        const final_value = if (globals_text.len == 0)
            try allocator.dupe(u8, sec.body)
        else if (sec.body.len == 0)
            try allocator.dupe(u8, globals_text)
        else
            try std.mem.join(allocator, "\n", &.{ globals_text, sec.body });
        errdefer allocator.free(final_value);

        const key_copy = try allocator.dupe(u8, sec.key_slice);
        errdefer allocator.free(key_copy);

        if (try map.fetchPut(key_copy, final_value)) |old| {
            allocator.free(old.key);
            allocator.free(old.value);
        }
    }

    return ParsedLashfile{
        .sections = map,
        .globals = globals_map,
        .globals_script = globals_text,
    };
}

pub fn parseEntries(
    allocator: std.mem.Allocator,
    segments: []const []const u8,
) !std.StringHashMap([]const u8) {
    var parsed = try parseLashfile(allocator, segments);
    var it = parsed.globals.iterator();
    while (it.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        allocator.free(entry.value_ptr.*);
    }
    parsed.globals.deinit(allocator);
    allocator.free(parsed.globals_script);
    return parsed.sections;
}

fn isNuEnvGlobal(var_def: []const u8, var_name: []const u8) bool {
    var is_env = false;
    var lines = std.mem.splitScalar(u8, var_def, '\n');
    while (lines.next()) |line| {
        if (parseNuVarAssignment(line)) |info| {
            if (std.mem.eql(u8, info.name, var_name)) {
                is_env = info.is_env;
            }
        }
    }
    return is_env;
}

fn isMpshEnvGlobal(var_def: []const u8, var_name: []const u8) bool {
    var is_env = false;
    var lines = std.mem.splitScalar(u8, var_def, '\n');
    while (lines.next()) |line| {
        if (parseMpshVarAssignment(line)) |info| {
            if (std.mem.eql(u8, info.name, var_name)) {
                is_env = info.is_env;
            }
        }
    }
    return is_env;
}

pub fn constructGlobalPrintBody(
    allocator: std.mem.Allocator,
    globals_script: []const u8,
    var_name: []const u8,
) ![]const u8 {
    return constructGlobalPrintBodyForShell(allocator, .bash_like, globals_script, var_name, "");
}

pub fn constructGlobalPrintBodyForShell(
    allocator: std.mem.Allocator,
    shell_kind: ShellKind,
    globals_script: []const u8,
    var_name: []const u8,
    var_def: []const u8,
) ![]const u8 {
    return switch (shell_kind) {
        .bash_like => std.fmt.allocPrint(allocator, "{s}\nprintf '%s\\n' \"${{{s}[@]}}\"", .{ globals_script, var_name }),
        .posix_sh => std.fmt.allocPrint(allocator, "{s}\nprintf '%s\\n' \"${{{s}}}\"", .{ globals_script, var_name }),
        .fish => std.fmt.allocPrint(allocator, "{s}\nprintf '%s\\n' ${s}", .{ globals_script, var_name }),
        .nu => if (isNuEnvGlobal(var_def, var_name))
            std.fmt.allocPrint(allocator, "{s}\nprint $env.{s}", .{ globals_script, var_name })
        else
            std.fmt.allocPrint(allocator, "{s}\nprint ${s}", .{ globals_script, var_name }),
        .mpsh => if (isMpshEnvGlobal(var_def, var_name))
            std.fmt.allocPrint(allocator, "{s}\nprint(${s})", .{ globals_script, var_name })
        else
            std.fmt.allocPrint(allocator, "{s}\nprint({s})", .{ globals_script, var_name }),
    };
}

fn stripCarriageReturns(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\r') == null) {
        return allocator.dupe(u8, text);
    }
    var lines = std.mem.splitScalar(u8, text, '\n');
    var slices: std.ArrayList([]const u8) = .empty;
    defer slices.deinit(allocator);
    while (lines.next()) |line| {
        try slices.append(allocator, std.mem.trimEnd(u8, line, "\r"));
    }
    return std.mem.join(allocator, "\n", slices.items);
}

pub fn printMap(map: *std.StringHashMap([]const u8)) void {
    var it = map.*.iterator();
    while (it.next()) |entry| {
        std.debug.print("Key:\n{s}\n\nValue:\n{s}\n\n~~~~~~~~~~~~~~~~~~\n\n", .{ entry.key_ptr.*, entry.value_ptr.* });
    }
}

pub fn freeMap(allocator: std.mem.Allocator, map: *std.StringHashMap([]const u8)) void {
    var it = map.iterator();
    while (it.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        allocator.free(entry.value_ptr.*);
    }
    map.deinit();
}

fn trimLeadingBlankLines(text: []const u8) []const u8 {
    var rest = text;
    while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
        if (std.mem.trim(u8, rest[0..nl], " \t\r").len == 0) {
            rest = rest[nl + 1 ..];
        } else {
            return rest;
        }
    }
    if (std.mem.trim(u8, rest, " \t\r").len == 0) return "";
    return rest;
}

fn stripCommonIndent(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (text.len == 0) return allocator.dupe(u8, "");

    var min_indent: ?usize = null;
    var scan_it = std.mem.splitScalar(u8, text, '\n');
    while (scan_it.next()) |raw_line| {
        const no_cr = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.trim(u8, no_cr, " \t").len == 0) continue;

        var indent: usize = 0;
        while (indent < no_cr.len and (no_cr[indent] == ' ' or no_cr[indent] == '\t')) : (indent += 1) {}
        min_indent = if (min_indent) |cur| @min(cur, indent) else indent;
    }

    const strip_len = min_indent orelse 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var slices: std.ArrayList([]const u8) = .empty;
    defer slices.deinit(allocator);
    while (lines.next()) |raw_line| {
        const no_cr = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.trim(u8, no_cr, " \t").len == 0) {
            try slices.append(allocator, "");
        } else {
            try slices.append(allocator, no_cr[@min(strip_len, no_cr.len)..]);
        }
    }
    return std.mem.join(allocator, "\n", slices.items);
}

pub fn constructShellFile(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    return constructShellFileForShell(allocator, default_shell, text);
}

pub fn constructShellFileForShell(
    allocator: std.mem.Allocator,
    shell_spec: []const u8,
    text: []const u8,
) ![]const u8 {
    const trimmed = blk: {
        const s = std.mem.trim(u8, shell_spec, " \t");
        break :blk if (s.len > 0) s else default_shell;
    };

    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    const first_tok = it.next().?;
    const second_tok = it.next();
    const third_tok = it.next();

    if (std.mem.indexOfScalar(u8, first_tok, '/') != null) {
        if (second_tok == null) {
            return std.fmt.allocPrint(allocator, "#!{s}\n\n{s}", .{ first_tok, text });
        }
        if (std.mem.eql(u8, std.fs.path.basename(first_tok), "env") and third_tok != null and !std.mem.eql(u8, second_tok.?, "-S")) {
            const rest = std.mem.trimStart(u8, trimmed[first_tok.len..], " \t");
            return std.fmt.allocPrint(allocator, "#!{s} -S {s}\n\n{s}", .{ first_tok, rest, text });
        }
        return std.fmt.allocPrint(allocator, "#!{s}\n\n{s}", .{ trimmed, text });
    }

    if (std.mem.eql(u8, first_tok, "env")) {
        const rest = std.mem.trimStart(u8, trimmed["env".len..], " \t");
        if (rest.len == 0) {
            return std.fmt.allocPrint(allocator, "#!/usr/bin/env {s}\n\n{s}", .{ default_shell, text });
        }
        if (third_tok != null and !std.mem.eql(u8, second_tok.?, "-S")) {
            return std.fmt.allocPrint(allocator, "#!/usr/bin/env -S {s}\n\n{s}", .{ rest, text });
        }
        return std.fmt.allocPrint(allocator, "#!/usr/bin/env {s}\n\n{s}", .{ rest, text });
    }

    if (second_tok == null) {
        return std.fmt.allocPrint(allocator, "#!/usr/bin/env {s}\n\n{s}", .{ first_tok, text });
    }
    return std.fmt.allocPrint(allocator, "#!/usr/bin/env -S {s}\n\n{s}", .{ trimmed, text });
}

const TempFile = struct {
    allocator: std.mem.Allocator,
    path: [:0]const u8,

    /// Creates a new temporary file with the given contents.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, contents: []const u8) !TempFile {
        const cwd = std.Io.Dir.cwd();
        const block_mask = handledSignalMask();
        while (true) {
            var buf: [4]u8 = undefined;
            io.random(&buf);
            const rand_num = std.mem.readInt(u32, &buf, .little);
            const path = try std.fmt.allocPrintSentinel(allocator, "lash_{x}.sh", .{rand_num}, 0);

            var old_mask: std.posix.sigset_t = undefined;
            std.posix.sigprocmask(std.posix.SIG.BLOCK, &block_mask, &old_mask);
            var file = cwd.createFile(io, path, .{ .exclusive = true }) catch |err| {
                std.posix.sigprocmask(std.posix.SIG.SETMASK, &old_mask, null);
                allocator.free(path);
                if (err == error.PathAlreadyExists) continue;
                return err;
            };
            global_temp_path.store(path.ptr, .release);
            std.posix.sigprocmask(std.posix.SIG.SETMASK, &old_mask, null);

            errdefer {
                std.posix.sigprocmask(std.posix.SIG.BLOCK, &block_mask, &old_mask);
                if (global_temp_path.swap(null, .acq_rel) != null) {
                    cwd.deleteFile(io, path) catch {};
                }
                std.posix.sigprocmask(std.posix.SIG.SETMASK, &old_mask, null);
                allocator.free(path);
            }
            defer file.close(io);

            var w = file.writer(io, &.{});
            try std.Io.Writer.writeAll(&w.interface, contents);
            try w.interface.flush();

            return TempFile{
                .allocator = allocator,
                .path = path,
            };
        }
    }

    /// Deletes the temporary file and frees the path.
    pub fn delete(self: *TempFile, io: std.Io) !void {
        const block_mask = handledSignalMask();
        var old_mask: std.posix.sigset_t = undefined;
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &block_mask, &old_mask);
        _ = global_temp_path.swap(null, .acq_rel);
        defer {
            self.allocator.free(self.path);
            std.posix.sigprocmask(std.posix.SIG.SETMASK, &old_mask, null);
        }
        const cwd = std.Io.Dir.cwd();
        cwd.deleteFile(io, self.path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
};

pub fn runShellFile(io: std.Io, path: [:0]const u8) !u8 {
    return runShellFileForShell(std.heap.page_allocator, io, default_shell, path);
}

pub fn runShellFileForShell(
    allocator: std.mem.Allocator,
    io: std.Io,
    shell_spec: []const u8,
    path: [:0]const u8,
) !u8 {
    const trimmed = blk: {
        const s = std.mem.trim(u8, shell_spec, " \t");
        break :blk if (s.len > 0) s else default_shell;
    };

    var argv_list: std.ArrayList([]const u8) = .empty;
    defer argv_list.deinit(allocator);

    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    while (it.next()) |tok| {
        try argv_list.append(allocator, tok);
    }
    try argv_list.append(allocator, path);

    var child = try std.process.spawn(io, .{
        .argv = argv_list.items,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    defer child.kill(io);
    const status = try child.wait(io);
    return switch (status) {
        .exited => |code| code,
        .signal => |sig| 128 +| @as(u8, @truncate(@intFromEnum(sig))),
        .stopped => |sig| 128 +| @as(u8, @truncate(@intFromEnum(sig))),
        .unknown => 1,
    };
}

pub fn printHelp() void {
    const helpMsg =
        \\Usage: lash [-s|--shell <shell>] <section>|<global>|<command>
        \\Options:
        \\ -s, --shell <shell> : shell to execute tasks with (default: bash).
        \\                       Overrides LASH_SHELL in lashfile and environment.
        \\                       Examples: bash, zsh, ksh, dash, sh, fish, nu, mpsh
        \\ -h, --help          : show this help message
        \\
        \\Available commands:
        \\ sections            : print the sections from your lashfile
        \\ globals             : print the global variables from your lashfile
        \\ completions         : prints the shell script to enable
        \\                        tab completions for your lashfile.
        \\ print <name>        : prints the shell code from the specified
        \\                        section or global; does not execute anything.
        \\
    ;
    std.debug.print("{s}\n", .{helpMsg});
}

pub fn printCompletionScript(init: std.process.Init) !void {
    const text =
        \\# Place this script inside a file named 'lash'.
        \\# It should be located alongside your other bash completion scripts.
        \\
        \\# Completions for lash
        \\_lash()
        \\{
        \\  local lash_cmd="${COMP_WORDS[0]:-lash}"
        \\  local cur="${COMP_WORDS[COMP_CWORD]}"
        \\  local prev="${COMP_WORDS[COMP_CWORD-1]}"
        \\  if [ "${prev}" == "-s" ] || [ "${prev}" == "--shell" ]; then
        \\    COMPREPLY=($(compgen -W "bash zsh ksh dash sh fish nu mpsh" -- "${cur}"))
        \\    return
        \\  fi
        \\  if [[ "${cur}" == --shell=* ]]; then
        \\    local prefix="${cur#--shell=}"
        \\    COMPREPLY=($(compgen -P "--shell=" -W "bash zsh ksh dash sh fish nu mpsh" -- "${prefix}"))
        \\    return
        \\  fi
        \\  local shell_args=()
        \\  local pos_words=()
        \\  local pos_cword=0
        \\  local i=1
        \\  while [ "${i}" -lt "${#COMP_WORDS[@]}" ]; do
        \\    local w="${COMP_WORDS[i]}"
        \\    if [ "${w}" == "-s" ] || [ "${w}" == "--shell" ]; then
        \\      if [ "$((i + 1))" -lt "${#COMP_WORDS[@]}" ] && [ "$((i + 1))" -ne "${COMP_CWORD}" ]; then
        \\        shell_args=("-s" "${COMP_WORDS[i+1]}")
        \\      fi
        \\      i=$((i + 2))
        \\      continue
        \\    elif [[ "${w}" == --shell=* ]]; then
        \\      if [ "${i}" -ne "${COMP_CWORD}" ]; then
        \\        shell_args=("${w}")
        \\      fi
        \\      i=$((i + 1))
        \\      continue
        \\    fi
        \\    if [ "${i}" -eq "${COMP_CWORD}" ]; then
        \\      pos_cword="${#pos_words[@]}"
        \\    fi
        \\    pos_words+=("${w}")
        \\    i=$((i + 1))
        \\  done
        \\  local dynamic_sections=$("${lash_cmd}" "${shell_args[@]}" sections 2>/dev/null)
        \\  local dynamic_globals=$("${lash_cmd}" "${shell_args[@]}" globals 2>/dev/null)
        \\  if [ "${pos_cword}" == "1" ] && [ "${pos_words[0]}" == "print" ]; then
        \\    COMPREPLY=($(compgen -W "${dynamic_sections} ${dynamic_globals}" -- "${cur}"))
        \\    return
        \\  fi
        \\  if [ "${pos_cword}" != "0" ]; then
        \\    return
        \\  fi
        \\  local static_commands="sections globals completions print help"
        \\  if [[ "${cur}" == -* ]]; then
        \\    COMPREPLY=($(compgen -W "-s --shell -h --help" -- "${cur}"))
        \\    return
        \\  fi
        \\  COMPREPLY=($(compgen -W "${dynamic_sections} ${dynamic_globals} ${static_commands}" -- "${cur}"))
        \\} &&
        \\  complete -F _lash lash
    ;
    try println(init, text);
}

pub fn println(init: std.process.Init, text: []const u8) !void {
    var buf: [1024 * 10]u8 = undefined;
    var writer = std.Io.File.stdout().writer(init.io, &buf);
    const stdout = &writer.interface;
    try stdout.print("{s}\n", .{text});
    try stdout.flush();
}

pub fn printTarget(init: std.process.Init, args: []const [:0]const u8, parsed: ParsedLashfile) !void {
    const target_name = if (args.len >= 3) args[2] else null;
    try printTargetName(init, target_name, parsed);
}

pub fn printTargetName(init: std.process.Init, target_name: ?[]const u8, parsed: ParsedLashfile) !void {
    _ = try printTargetNameStatus(init, target_name, parsed);
}

fn printTargetNameStatus(init: std.process.Init, target_name: ?[]const u8, parsed: ParsedLashfile) !u8 {
    const name = target_name orelse {
        printHelp();
        return 0;
    };
    if (parsed.sections.get(name)) |val| {
        try println(init, val);
        return 0;
    }
    if (parsed.globals.get(name)) |val| {
        try println(init, val);
        return 0;
    }
    std.debug.print("Section or global '{s}' not found.\n", .{name});
    return 1;
}

test "runShellFile handles signal-terminated child and cleans up temp file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const script = try constructShellFile(allocator, "kill -TERM $$\n");
    defer allocator.free(script);

    var temp = try TempFile.create(allocator, io, script);
    const path_copy = try allocator.dupe(u8, temp.path);
    defer allocator.free(path_copy);

    const code = blk: {
        defer temp.delete(io) catch unreachable;
        break :blk try runShellFile(io, temp.path);
    };

    try std.testing.expectEqual(@as(u8, 128 + @intFromEnum(std.posix.SIG.TERM)), code);
    try std.testing.expectEqual(@as(?[*:0]const u8, null), global_temp_path.load(.acquire));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().openFile(io, path_copy, .{}));
}

test "TempFile.delete tolerates already-removed file without leaking" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var temp = try TempFile.create(allocator, io, "#!/bin/bash\nexit 0\n");
    try std.Io.Dir.cwd().deleteFile(io, temp.path);
    try temp.delete(io);
    try std.testing.expectEqual(@as(?[*:0]const u8, null), global_temp_path.load(.acquire));
}

test "splitAtIndentedLines and parseEntries parse multiple sections" {
    const allocator = std.testing.allocator;
    const sample =
        \\first:
        \\    echo "one"
        \\
        \\second:
        \\    echo "two: colon"
        \\    echo "three"
        \\
    ;

    const sections = try splitAtIndentedLines(allocator, sample);
    defer allocator.free(sections);
    try std.testing.expectEqual(@as(usize, 2), sections.len);

    var entries = try parseEntries(allocator, sections);
    defer freeMap(allocator, &entries);

    try std.testing.expectEqualStrings("echo \"one\"", entries.get("first").?);
    try std.testing.expectEqualStrings("echo \"two: colon\"\necho \"three\"", entries.get("second").?);
}

test "global variables are prepended to all sections and excluded from section keys" {
    const allocator = std.testing.allocator;
    const sample =
        "GREETING=\"Hello\"\n" ++
        "TARGET=world\n\n" ++
        "hello:\n" ++
        "\techo \"$GREETING $TARGET\"\n\n" ++
        "bye:\n" ++
        "\techo \"Goodbye $TARGET\"\n";

    const segments = try splitAtIndentedLines(allocator, sample);
    defer allocator.free(segments);

    var entries = try parseEntries(allocator, segments);
    defer freeMap(allocator, &entries);

    try std.testing.expectEqual(@as(usize, 2), entries.count());
    try std.testing.expectEqualStrings(
        "GREETING=\"Hello\"\nTARGET=world\necho \"$GREETING $TARGET\"",
        entries.get("hello").?,
    );
    try std.testing.expectEqualStrings(
        "GREETING=\"Hello\"\nTARGET=world\necho \"Goodbye $TARGET\"",
        entries.get("bye").?,
    );
}

test "global variables anywhere unindented and containing colons are handled properly" {
    const allocator = std.testing.allocator;
    const sample =
        \\# Top-level comment
        \\URL="http://localhost:8080"
        \\PATH_PREFIX=/opt/custom/bin:
        \\
        \\first:
        \\    LOCAL_ONLY="scoped"
        \\    echo "$URL $LOCAL_ONLY"
        \\
        \\export IMAGE=alpine:3.20
        \\readonly RETRIES=3
        \\
        \\second:
        \\    echo "$IMAGE $RETRIES"
        \\
        \\FINAL_FLAG+=--verbose
        \\
    ;

    const segments = try splitAtIndentedLines(allocator, sample);
    defer allocator.free(segments);

    var entries = try parseEntries(allocator, segments);
    defer freeMap(allocator, &entries);

    try std.testing.expectEqual(@as(usize, 2), entries.count());

    const expected_globals =
        \\URL="http://localhost:8080"
        \\PATH_PREFIX=/opt/custom/bin:
        \\export IMAGE=alpine:3.20
        \\readonly RETRIES=3
        \\FINAL_FLAG+=--verbose
    ;

    try std.testing.expectEqualStrings(
        expected_globals ++ "\nLOCAL_ONLY=\"scoped\"\necho \"$URL $LOCAL_ONLY\"",
        entries.get("first").?,
    );
    try std.testing.expectEqualStrings(
        expected_globals ++ "\necho \"$IMAGE $RETRIES\"",
        entries.get("second").?,
    );
}

test "multiline bash global variables preserve formatting and indentation" {
    const allocator = std.testing.allocator;
    const sample =
        "ITEMS=(\n" ++
        "\t\"alpha:1\"\n" ++
        "\t\"beta:2\"\n" ++
        ")\n" ++
        "BANNER=\"line one\n" ++
        "  indented line two\"\n" ++
        "CONTINUED=\"--one \\\n" ++
        "\t--two\"\n" ++
        "NESTED=\"$(echo \"inner (paren)\")\"\n\n" ++
        "run:\n" ++
        "\techo \"${ITEMS[0]}\" \"$BANNER\" \"$CONTINUED\" \"$NESTED\"\n";

    const segments = try splitAtIndentedLines(allocator, sample);
    defer allocator.free(segments);

    var entries = try parseEntries(allocator, segments);
    defer freeMap(allocator, &entries);

    try std.testing.expectEqual(@as(usize, 1), entries.count());
    const expected =
        "ITEMS=(\n" ++
        "\t\"alpha:1\"\n" ++
        "\t\"beta:2\"\n" ++
        ")\n" ++
        "BANNER=\"line one\n" ++
        "  indented line two\"\n" ++
        "CONTINUED=\"--one \\\n" ++
        "\t--two\"\n" ++
        "NESTED=\"$(echo \"inner (paren)\")\"\n" ++
        "echo \"${ITEMS[0]}\" \"$BANNER\" \"$CONTINUED\" \"$NESTED\"";
    try std.testing.expectEqualStrings(expected, entries.get("run").?);
}

test "executing a section script evaluates prepended global variables in bash" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const sample =
        \\APP_NAME="lash"
        \\PORTS=(8080 9090)
        \\
        \\check:
        \\    [ "$APP_NAME" = "lash" ] && [ "${PORTS[1]}" = "9090" ]
        \\
    ;

    const segments = try splitAtIndentedLines(allocator, sample);
    defer allocator.free(segments);

    var entries = try parseEntries(allocator, segments);
    defer freeMap(allocator, &entries);

    const script = try constructShellFile(allocator, entries.get("check").?);
    defer allocator.free(script);

    var temp = try TempFile.create(allocator, io, script);
    const code = blk: {
        defer temp.delete(io) catch unreachable;
        break :blk try runShellFile(io, temp.path);
    };

    try std.testing.expectEqual(@as(u8, 0), code);
}

test "parseLashfile extracts global variable names in order across declaration forms" {
    const allocator = std.testing.allocator;
    const sample =
        \\TEST="This is a test"
        \\export IMAGE=alpine:3.20
        \\declare -A MAP=([a]=1 [b]=2)
        \\FLAGS="--one"
        \\FLAGS+=" --two"
        \\
        \\first:
        \\    echo "$TEST"
        \\
    ;

    const segments = try splitAtIndentedLines(allocator, sample);
    defer allocator.free(segments);

    var parsed = try parseLashfile(allocator, segments);
    defer parsed.deinit(allocator);

    const keys = parsed.globals.keys();
    try std.testing.expectEqual(@as(usize, 4), keys.len);
    try std.testing.expectEqualStrings("TEST", keys[0]);
    try std.testing.expectEqualStrings("IMAGE", keys[1]);
    try std.testing.expectEqualStrings("MAP", keys[2]);
    try std.testing.expectEqualStrings("FLAGS", keys[3]);
    try std.testing.expectEqualStrings("FLAGS=\"--one\"\nFLAGS+=\" --two\"", parsed.globals.get("FLAGS").?);
}

test "ShellKind.fromSpec classifies common shells, paths, and env wrappers" {
    try std.testing.expectEqual(ShellKind.bash_like, ShellKind.fromSpec("bash"));
    try std.testing.expectEqual(ShellKind.bash_like, ShellKind.fromSpec("/bin/bash"));
    try std.testing.expectEqual(ShellKind.bash_like, ShellKind.fromSpec("zsh"));
    try std.testing.expectEqual(ShellKind.bash_like, ShellKind.fromSpec("/usr/bin/zsh"));
    try std.testing.expectEqual(ShellKind.bash_like, ShellKind.fromSpec("ksh"));
    try std.testing.expectEqual(ShellKind.bash_like, ShellKind.fromSpec("mksh"));
    try std.testing.expectEqual(ShellKind.posix_sh, ShellKind.fromSpec("dash"));
    try std.testing.expectEqual(ShellKind.posix_sh, ShellKind.fromSpec("/bin/sh"));
    try std.testing.expectEqual(ShellKind.fish, ShellKind.fromSpec("fish"));
    try std.testing.expectEqual(ShellKind.fish, ShellKind.fromSpec("/usr/bin/env fish"));
    try std.testing.expectEqual(ShellKind.nu, ShellKind.fromSpec("nu"));
    try std.testing.expectEqual(ShellKind.nu, ShellKind.fromSpec("nushell"));
    try std.testing.expectEqual(ShellKind.nu, ShellKind.fromSpec("/usr/bin/env -S nu --no-config-file"));
}

test "parseCliArgs handles -s, --shell, --shell=, help flags, and errors" {
    {
        const opts = try parseCliArgs(&[_][]const u8{ "lash", "build" });
        try std.testing.expectEqual(@as(?[]const u8, null), opts.shell);
        try std.testing.expectEqual(@as(usize, 1), opts.positional_len);
        try std.testing.expectEqualStrings("build", opts.positional[0]);
    }
    {
        const opts = try parseCliArgs(&[_][]const u8{ "lash", "-s", "zsh", "build" });
        try std.testing.expectEqualStrings("zsh", opts.shell.?);
        try std.testing.expectEqual(@as(usize, 1), opts.positional_len);
        try std.testing.expectEqualStrings("build", opts.positional[0]);
    }
    {
        const opts = try parseCliArgs(&[_][]const u8{ "lash", "--shell", "fish", "print", "GREETING" });
        try std.testing.expectEqualStrings("fish", opts.shell.?);
        try std.testing.expectEqual(@as(usize, 2), opts.positional_len);
        try std.testing.expectEqualStrings("print", opts.positional[0]);
        try std.testing.expectEqualStrings("GREETING", opts.positional[1]);
    }
    {
        const opts = try parseCliArgs(&[_][]const u8{ "lash", "--shell=nu", "globals" });
        try std.testing.expectEqualStrings("nu", opts.shell.?);
        try std.testing.expectEqualStrings("globals", opts.positional[0]);
    }
    {
        const opts = try parseCliArgs(&[_][]const u8{ "lash", "-sdash", "first" });
        try std.testing.expectEqualStrings("dash", opts.shell.?);
        try std.testing.expectEqualStrings("first", opts.positional[0]);
    }
    {
        const opts = try parseCliArgs(&[_][]const u8{ "lash", "--help" });
        try std.testing.expect(opts.show_help);
    }
    try std.testing.expectError(error.MissingShellValue, parseCliArgs(&[_][]const u8{ "lash", "-s" }));
    try std.testing.expectError(error.EmptyShellValue, parseCliArgs(&[_][]const u8{ "lash", "--shell=" }));
    try std.testing.expectError(error.UnknownOption, parseCliArgs(&[_][]const u8{ "lash", "--unknown" }));
}

test "resolveShell enforces CLI > lashfile > env > bash precedence" {
    try std.testing.expectEqualStrings("bash", resolveShell(null, null, null));
    try std.testing.expectEqualStrings("bash", resolveShell("  ", "", "\t"));
    try std.testing.expectEqualStrings("nu", resolveShell(null, null, "nu"));
    try std.testing.expectEqualStrings("fish", resolveShell(null, "fish", "nu"));
    try std.testing.expectEqualStrings("zsh", resolveShell("zsh", "fish", "nu"));
}

test "extractLashfileShell parses top-level LASH_SHELL and strips it from parsed globals" {
    const allocator = std.testing.allocator;
    const sample =
        \\# Configure shell
        \\LASH_SHELL="fish" # inline comment
        \\
        \\set GREETING "hello"
        \\
        \\greet:
        \\    LASH_SHELL="ignored_inside_section"
        \\    echo $GREETING
        \\
    ;

    try std.testing.expectEqualStrings("fish", extractLashfileShell(sample).?);
    try std.testing.expectEqualStrings("nu", parseLashShellLine("LASH_SHELL='nu'").?);
    try std.testing.expectEqualStrings("/bin/dash", parseLashShellLine("LASH_SHELL=/bin/dash # posix").?);
    try std.testing.expectEqualStrings("ksh", parseLashShellLine("export LASH_SHELL=\"ksh\"").?);
    try std.testing.expectEqual(@as(?[]const u8, null), parseLashShellLine("LASH_SHELL_OTHER=1"));

    const segments = try splitAtIndentedLinesForShell(allocator, .fish, sample);
    defer allocator.free(segments);
    var parsed = try parseLashfileForShell(allocator, .fish, segments);
    defer parsed.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), parsed.globals.count());
    try std.testing.expect(parsed.globals.contains("GREETING"));
    try std.testing.expect(!parsed.globals.contains("LASH_SHELL"));
    try std.testing.expectEqualStrings(
        "set GREETING \"hello\"\nLASH_SHELL=\"ignored_inside_section\"\necho $GREETING",
        parsed.sections.get("greet").?,
    );
}

test "constructShellFileForShell injects appropriate shebangs" {
    const allocator = std.testing.allocator;

    {
        const s = try constructShellFileForShell(allocator, "bash", "echo hi");
        defer allocator.free(s);
        try std.testing.expectEqualStrings("#!/usr/bin/env bash\n\necho hi", s);
    }
    {
        const s = try constructShellFileForShell(allocator, "zsh", "echo hi");
        defer allocator.free(s);
        try std.testing.expectEqualStrings("#!/usr/bin/env zsh\n\necho hi", s);
    }
    {
        const s = try constructShellFileForShell(allocator, "nu", "print hi");
        defer allocator.free(s);
        try std.testing.expectEqualStrings("#!/usr/bin/env nu\n\nprint hi", s);
    }
    {
        const s = try constructShellFileForShell(allocator, "/bin/dash", "echo hi");
        defer allocator.free(s);
        try std.testing.expectEqualStrings("#!/bin/dash\n\necho hi", s);
    }
    {
        const s = try constructShellFileForShell(allocator, "/usr/bin/env fish", "echo hi");
        defer allocator.free(s);
        try std.testing.expectEqualStrings("#!/usr/bin/env fish\n\necho hi", s);
    }
    {
        const s = try constructShellFileForShell(allocator, "bash -euo pipefail", "echo hi");
        defer allocator.free(s);
        try std.testing.expectEqualStrings("#!/usr/bin/env -S bash -euo pipefail\n\necho hi", s);
    }
}

test "fish globals and multiline set blocks parse and format print body" {
    const allocator = std.testing.allocator;
    const sample =
        "LASH_SHELL=\"fish\"\n" ++
        "set GREETING \"Hello\"\n" ++
        "set -gx URL \"http://localhost:8080:\"\n" ++
        "set ITEMS \\\n" ++
        "    \"alpha:1\" \\\n" ++
        "    \"beta:2\"\n" ++
        "set -q SOME_QUERY\n\n" ++
        "run:\n" ++
        "    echo $GREETING $URL $ITEMS[1]\n";

    const segments = try splitAtIndentedLinesForShell(allocator, .fish, sample);
    defer allocator.free(segments);
    var parsed = try parseLashfileForShell(allocator, .fish, segments);
    defer parsed.deinit(allocator);

    const keys = parsed.globals.keys();
    try std.testing.expectEqual(@as(usize, 3), keys.len);
    try std.testing.expectEqualStrings("GREETING", keys[0]);
    try std.testing.expectEqualStrings("URL", keys[1]);
    try std.testing.expectEqualStrings("ITEMS", keys[2]);

    const print_body = try constructGlobalPrintBodyForShell(
        allocator,
        .fish,
        parsed.globals_script,
        "ITEMS",
        parsed.globals.get("ITEMS").?,
    );
    defer allocator.free(print_body);
    try std.testing.expect(std.mem.endsWith(u8, print_body, "\nprintf '%s\\n' $ITEMS"));
}

test "nu globals and multiline structures parse and distinguish let vs $env" {
    const allocator = std.testing.allocator;
    const sample =
        \\LASH_SHELL="nu"
        \\let GREETING = "Hello"
        \\const APP_PORT: int = 8080
        \\let CONFIG: record<host: string, port: int> = {
        \\    host: "http://localhost:8080"
        \\    port: 8080
        \\}
        \\$env.API_TOKEN = "secret:token:"
        \\
        \\serve:
        \\    print $"($GREETING) ($CONFIG.host):($APP_PORT)"
        \\
    ;

    const segments = try splitAtIndentedLinesForShell(allocator, .nu, sample);
    defer allocator.free(segments);
    var parsed = try parseLashfileForShell(allocator, .nu, segments);
    defer parsed.deinit(allocator);

    const keys = parsed.globals.keys();
    try std.testing.expectEqual(@as(usize, 4), keys.len);
    try std.testing.expectEqualStrings("GREETING", keys[0]);
    try std.testing.expectEqualStrings("APP_PORT", keys[1]);
    try std.testing.expectEqualStrings("CONFIG", keys[2]);
    try std.testing.expectEqualStrings("API_TOKEN", keys[3]);
    try std.testing.expectEqual(@as(usize, 1), parsed.sections.count());
    try std.testing.expect(parsed.sections.contains("serve"));

    const let_body = try constructGlobalPrintBodyForShell(
        allocator,
        .nu,
        parsed.globals_script,
        "GREETING",
        parsed.globals.get("GREETING").?,
    );
    defer allocator.free(let_body);
    try std.testing.expect(std.mem.endsWith(u8, let_body, "\nprint $GREETING"));

    const env_body = try constructGlobalPrintBodyForShell(
        allocator,
        .nu,
        parsed.globals_script,
        "API_TOKEN",
        parsed.globals.get("API_TOKEN").?,
    );
    defer allocator.free(env_body);
    try std.testing.expect(std.mem.endsWith(u8, env_body, "\nprint $env.API_TOKEN"));
}

test "executing section and global print body in dash / POSIX sh works without bashisms" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const sample =
        \\LASH_SHELL="dash"
        \\APP_NAME="lash-posix"
        \\export ENDPOINT="http://127.0.0.1:9000"
        \\
        \\verify:
        \\    [ "$APP_NAME" = "lash-posix" ] && [ "$ENDPOINT" = "http://127.0.0.1:9000" ]
        \\
    ;

    const shell_name = extractLashfileShell(sample).?;
    const kind = ShellKind.fromSpec(shell_name);
    try std.testing.expectEqual(ShellKind.posix_sh, kind);

    const segments = try splitAtIndentedLinesForShell(allocator, kind, sample);
    defer allocator.free(segments);
    var parsed = try parseLashfileForShell(allocator, kind, segments);
    defer parsed.deinit(allocator);

    // 1. Execute section under dash (falling back to sh if dash is unavailable).
    {
        const script = try constructShellFileForShell(allocator, shell_name, parsed.sections.get("verify").?);
        defer allocator.free(script);
        var temp = try TempFile.create(allocator, io, script);
        defer temp.delete(io) catch unreachable;

        const code = runShellFileForShell(allocator, io, shell_name, temp.path) catch |err| switch (err) {
            error.FileNotFound => try runShellFileForShell(allocator, io, "sh", temp.path),
            else => return err,
        };
        try std.testing.expectEqual(@as(u8, 0), code);
    }

    // 2. Verify global print body executes cleanly in dash/sh and produces exact output.
    {
        const print_body = try constructGlobalPrintBodyForShell(
            allocator,
            kind,
            parsed.globals_script,
            "APP_NAME",
            parsed.globals.get("APP_NAME").?,
        );
        defer allocator.free(print_body);

        const wrapped = try std.fmt.allocPrint(
            allocator,
            "out=\"$(\n{s}\n)\"\n[ \"$out\" = \"lash-posix\" ]\n",
            .{print_body},
        );
        defer allocator.free(wrapped);

        const script = try constructShellFileForShell(allocator, shell_name, wrapped);
        defer allocator.free(script);
        var temp = try TempFile.create(allocator, io, script);
        defer temp.delete(io) catch unreachable;

        const code = runShellFileForShell(allocator, io, shell_name, temp.path) catch |err| switch (err) {
            error.FileNotFound => try runShellFileForShell(allocator, io, "sh", temp.path),
            else => return err,
        };
        try std.testing.expectEqual(@as(u8, 0), code);
    }
}

test "optional installed shells (zsh, ksh, fish, nu) execute generated scripts when present" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const Case = struct {
        shell: []const u8,
        lashfile: []const u8,
    };
    const cases = [_]Case{
        .{
            .shell = "zsh",
            .lashfile =
            \\GREETING="hello-zsh"
            \\check:
            \\    [[ "$GREETING" == "hello-zsh" ]]
            ,
        },
        .{
            .shell = "ksh",
            .lashfile =
            \\GREETING="hello-ksh"
            \\check:
            \\    [ "$GREETING" = "hello-ksh" ]
            ,
        },
        .{
            .shell = "fish",
            .lashfile =
            \\set GREETING "hello-fish"
            \\check:
            \\    test "$GREETING" = "hello-fish"
            ,
        },
        .{
            .shell = "nu",
            .lashfile =
            \\let GREETING = "hello-nu"
            \\check:
            \\    if $GREETING != "hello-nu" { exit 1 }
            ,
        },
        .{
            .shell = "mpsh",
            .lashfile =
            \\$GREETING = "hello-mpsh"
            \\ITEMS = [
            \\    "a",
            \\    "b",
            \\]
            \\check:
            \\    for item in ITEMS:
            \\        if item == "a":
            \\            assert $GREETING == "hello-mpsh"
            ,
        },
    };

    for (cases) |c| {
        const kind = ShellKind.fromSpec(c.shell);
        const segments = try splitAtIndentedLinesForShell(allocator, kind, c.lashfile);
        defer allocator.free(segments);
        var parsed = try parseLashfileForShell(allocator, kind, segments);
        defer parsed.deinit(allocator);

        const script = try constructShellFileForShell(allocator, c.shell, parsed.sections.get("check").?);
        defer allocator.free(script);
        var temp = try TempFile.create(allocator, io, script);
        defer temp.delete(io) catch unreachable;

        const code = runShellFileForShell(allocator, io, c.shell, temp.path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        try std.testing.expectEqual(@as(u8, 0), code);
    }
}

test "stripCommonIndent preserves relative nested block indentation and leading blank lines" {
    const allocator = std.testing.allocator;
    const sample =
        "nested:\n" ++
        "    \n" ++
        "    for f in flags:\n" ++
        "        if f == \"-O2\":\n" ++
        "            print(f)\n" ++
        "        \n" ++
        "        print(\"checked\")\n" ++
        "    print(\"done\")\n";

    const segments = try splitAtIndentedLinesForShell(allocator, .mpsh, sample);
    defer allocator.free(segments);
    var parsed = try parseLashfileForShell(allocator, .mpsh, segments);
    defer parsed.deinit(allocator);

    const expected =
        "for f in flags:\n" ++
        "    if f == \"-O2\":\n" ++
        "        print(f)\n" ++
        "\n" ++
        "    print(\"checked\")\n" ++
        "print(\"done\")";
    try std.testing.expectEqualStrings(expected, parsed.sections.get("nested").?);
}

test "executeParsedTarget propagates non-zero exit status and cleans up temp file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const sample =
        \\ok:
        \\    exit 0
        \\
        \\fail:
        \\    exit 42
        \\
    ;

    const segments = try splitAtIndentedLinesForShell(allocator, .bash_like, sample);
    defer allocator.free(segments);
    var parsed = try parseLashfileForShell(allocator, .bash_like, segments);
    defer parsed.deinit(allocator);

    const ok_code = try executeParsedTarget(allocator, io, "bash", .bash_like, parsed, "ok");
    try std.testing.expectEqual(@as(u8, 0), ok_code);
    try std.testing.expectEqual(@as(?[*:0]const u8, null), global_temp_path.load(.acquire));

    const fail_code = try executeParsedTarget(allocator, io, "bash", .bash_like, parsed, "fail");
    try std.testing.expectEqual(@as(u8, 42), fail_code);
    try std.testing.expectEqual(@as(?[*:0]const u8, null), global_temp_path.load(.acquire));

    const missing_code = try executeParsedTarget(allocator, io, "bash", .bash_like, parsed, "nonexistent");
    try std.testing.expectEqual(@as(u8, 1), missing_code);

    const bad_shell_code = try executeParsedTarget(allocator, io, "nonexistent_shell_xyz_123", .posix_sh, parsed, "ok");
    try std.testing.expectEqual(@as(u8, 1), bad_shell_code);
    try std.testing.expectEqual(@as(?[*:0]const u8, null), global_temp_path.load(.acquire));
}

test "mpsh globals, multiline brackets/braces/triple-quotes, and print bodies parse cleanly" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectEqual(ShellKind.mpsh, ShellKind.fromSpec("mpsh"));
    try std.testing.expectEqual(ShellKind.mpsh, ShellKind.fromSpec("mpsh --no-rc"));
    try std.testing.expectEqual(ShellKind.mpsh, ShellKind.fromSpec("/usr/bin/env -S mpsh --no-rc"));

    const sample =
        \\$LASH_SHELL = "mpsh --no-rc"
        \\$CC = "clang"
        \\URL = "http://localhost:8080:"
        \\PORT: int = 8080
        \\CFLAGS = [
        \\    "-O2",
        \\    "-Wall", # comment with ] inside
        \\]
        \\CFLAGS += ["-Wextra"]
        \\CONFIG = {
        \\    "host": "localhost",
        \\    "url": "http://localhost:8080:",
        \\}
        \\BANNER = """line one
        \\  indented line two"""
        \\
        \\build:
        \\    found = False
        \\    for flag in CFLAGS:
        \\        if flag == "-Wextra":
        \\            found = True
        \\    assert found
        \\    assert $CC == "clang"
        \\    assert PORT == 8080
        \\    assert CONFIG["host"] == "localhost"
        \\
        \\fail_section:
        \\    import sys
        \\    sys.exit(7)
        \\
    ;

    const shell_spec = extractLashfileShell(sample).?;
    try std.testing.expectEqualStrings("mpsh --no-rc", shell_spec);
    const kind = ShellKind.fromSpec(shell_spec);
    try std.testing.expectEqual(ShellKind.mpsh, kind);

    const segments = try splitAtIndentedLinesForShell(allocator, kind, sample);
    defer allocator.free(segments);
    var parsed = try parseLashfileForShell(allocator, kind, segments);
    defer parsed.deinit(allocator);

    const keys = parsed.globals.keys();
    try std.testing.expectEqual(@as(usize, 6), keys.len);
    try std.testing.expectEqualStrings("CC", keys[0]);
    try std.testing.expectEqualStrings("URL", keys[1]);
    try std.testing.expectEqualStrings("PORT", keys[2]);
    try std.testing.expectEqualStrings("CFLAGS", keys[3]);
    try std.testing.expectEqualStrings("CONFIG", keys[4]);
    try std.testing.expectEqualStrings("BANNER", keys[5]);
    try std.testing.expectEqual(@as(usize, 2), parsed.sections.count());

    const env_print = try constructGlobalPrintBodyForShell(
        allocator,
        .mpsh,
        parsed.globals_script,
        "CC",
        parsed.globals.get("CC").?,
    );
    defer allocator.free(env_print);
    try std.testing.expect(std.mem.endsWith(u8, env_print, "\nprint($CC)"));

    const py_print = try constructGlobalPrintBodyForShell(
        allocator,
        .mpsh,
        parsed.globals_script,
        "CFLAGS",
        parsed.globals.get("CFLAGS").?,
    );
    defer allocator.free(py_print);
    try std.testing.expect(std.mem.endsWith(u8, py_print, "\nprint(CFLAGS)"));

    // Execute under real mpsh if installed.
    {
        const script = try constructShellFileForShell(allocator, shell_spec, parsed.sections.get("build").?);
        defer allocator.free(script);
        var temp = try TempFile.create(allocator, io, script);
        defer temp.delete(io) catch unreachable;

        const maybe_code: ?u8 = runShellFileForShell(allocator, io, shell_spec, temp.path) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (maybe_code) |code| {
            try std.testing.expectEqual(@as(u8, 0), code);
            const fail_code = try executeParsedTarget(allocator, io, shell_spec, kind, parsed, "fail_section");
            try std.testing.expectEqual(@as(u8, 7), fail_code);
        }
    }
}
