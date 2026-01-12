//! nanocode - minimal claude code alternative in Zig

const std = @import("std");
const Allocator = std.mem.Allocator;
const posix = std.posix;

const api_url = "https://api.anthropic.com/v1/messages";
const model = "claude-opus-4-5";

const Color = struct {
    const reset = "\x1b[0m";
    const bold = "\x1b[1m";
    const dim = "\x1b[2m";
    const blue = "\x1b[34m";
    const cyan = "\x1b[36m";
    const green = "\x1b[32m";
    const red = "\x1b[31m";
};

fn print(comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrint(std.heap.page_allocator, fmt, args) catch return;
    defer std.heap.page_allocator.free(msg);
    _ = posix.write(posix.STDOUT_FILENO, msg) catch {};
}

fn readLine(buf: []u8) ?[]const u8 {
    var i: usize = 0;
    while (i < buf.len) {
        const n = posix.read(posix.STDIN_FILENO, buf[i .. i + 1]) catch return null;
        if (n == 0) return null;
        if (buf[i] == '\n') return buf[0..i];
        i += 1;
    }
    return buf[0..i];
}

fn runCommand(allocator: Allocator, argv: []const []const u8) ![]const u8 {
    var child = std.process.Child.init(argv, allocator);
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;
    try child.spawn();

    var stdout_list: std.ArrayList(u8) = .empty;
    var stderr_list: std.ArrayList(u8) = .empty;
    defer stdout_list.deinit(allocator);
    defer stderr_list.deinit(allocator);

    child.collectOutput(allocator, &stdout_list, &stderr_list, 10 * 1024 * 1024) catch {};
    _ = child.wait() catch {};

    if (stdout_list.items.len == 0 and stderr_list.items.len == 0) {
        return try allocator.dupe(u8, "(empty)");
    }

    var result: std.ArrayListUnmanaged(u8) = .empty;
    if (stdout_list.items.len > 0) try result.appendSlice(allocator, stdout_list.items);
    if (stderr_list.items.len > 0) {
        if (stdout_list.items.len > 0) try result.append(allocator, '\n');
        try result.appendSlice(allocator, stderr_list.items);
    }
    while (result.items.len > 0 and (result.items[result.items.len - 1] == '\n' or result.items[result.items.len - 1] == ' ')) {
        _ = result.pop();
    }
    return try result.toOwnedSlice(allocator);
}

fn toolRead(allocator: Allocator, args: std.json.Value) ![]const u8 {
    const obj = args.object;
    const path = obj.get("path").?.string;
    const offset: usize = if (obj.get("offset")) |v| @intCast(v.integer) else 0;
    const limit_opt: ?usize = if (obj.get("limit")) |v| @intCast(v.integer) else null;

    const file = std.fs.cwd().openFile(path, .{}) catch |err| {
        return std.fmt.allocPrint(allocator, "error: {}", .{err});
    };
    defer file.close();

    const content = file.readToEndAlloc(allocator, 10 * 1024 * 1024) catch |err| {
        return std.fmt.allocPrint(allocator, "error: {}", .{err});
    };
    defer allocator.free(content);

    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(allocator);

    var iter = std.mem.splitScalar(u8, content, '\n');
    while (iter.next()) |line| {
        try lines.append(allocator, line);
    }

    const limit = limit_opt orelse lines.items.len;
    const end = @min(offset + limit, lines.items.len);

    var result: std.ArrayListUnmanaged(u8) = .empty;
    for (offset..end) |i| {
        try result.writer(allocator).print("{d:4}| {s}\n", .{ i + 1, lines.items[i] });
    }

    return try result.toOwnedSlice(allocator);
}

fn toolWrite(allocator: Allocator, args: std.json.Value) ![]const u8 {
    const obj = args.object;
    const path = obj.get("path").?.string;
    const content = obj.get("content").?.string;

    const file = std.fs.cwd().createFile(path, .{}) catch |err| {
        return std.fmt.allocPrint(allocator, "error: {}", .{err});
    };
    defer file.close();
    file.writeAll(content) catch |err| {
        return std.fmt.allocPrint(allocator, "error: {}", .{err});
    };
    return try allocator.dupe(u8, "ok");
}

fn toolEdit(allocator: Allocator, args: std.json.Value) ![]const u8 {
    const obj = args.object;
    const path = obj.get("path").?.string;
    const old = obj.get("old").?.string;
    const new = obj.get("new").?.string;
    const replace_all = if (obj.get("all")) |v| v.bool else false;

    const file = std.fs.cwd().openFile(path, .{}) catch |err| {
        return std.fmt.allocPrint(allocator, "error: {}", .{err});
    };
    const content = file.readToEndAlloc(allocator, 10 * 1024 * 1024) catch |err| {
        file.close();
        return std.fmt.allocPrint(allocator, "error: {}", .{err});
    };
    file.close();
    defer allocator.free(content);

    var count: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOf(u8, content[pos..], old)) |idx| {
        count += 1;
        pos += idx + old.len;
    }

    if (count == 0) return try allocator.dupe(u8, "error: old_string not found");
    if (!replace_all and count > 1) {
        return std.fmt.allocPrint(allocator, "error: old_string appears {d} times, must be unique (use all=true)", .{count});
    }

    var result: std.ArrayListUnmanaged(u8) = .empty;
    var remaining = content;
    while (std.mem.indexOf(u8, remaining, old)) |idx| {
        try result.appendSlice(allocator, remaining[0..idx]);
        try result.appendSlice(allocator, new);
        remaining = remaining[idx + old.len ..];
        if (!replace_all) break;
    }
    try result.appendSlice(allocator, remaining);

    const new_content = try result.toOwnedSlice(allocator);
    defer allocator.free(new_content);

    const out_file = std.fs.cwd().createFile(path, .{}) catch |err| {
        return std.fmt.allocPrint(allocator, "error: {}", .{err});
    };
    defer out_file.close();
    out_file.writeAll(new_content) catch |err| {
        return std.fmt.allocPrint(allocator, "error: {}", .{err});
    };
    return try allocator.dupe(u8, "ok");
}

fn matchGlob(pattern: []const u8, path: []const u8) bool {
    if (std.mem.startsWith(u8, pattern, "**/")) {
        const rest = pattern[3..];
        var i: usize = 0;
        while (i <= path.len) : (i += 1) {
            if (matchSimpleGlob(rest, path[i..])) return true;
            while (i < path.len and path[i] != '/') : (i += 1) {}
        }
        return false;
    }
    return matchSimpleGlob(pattern, path);
}

fn matchSimpleGlob(pattern: []const u8, str: []const u8) bool {
    var p: usize = 0;
    var s: usize = 0;
    while (p < pattern.len and s < str.len) {
        if (pattern[p] == '*') {
            p += 1;
            if (p == pattern.len) return std.mem.indexOf(u8, str[s..], "/") == null;
            while (s < str.len and str[s] != '/') {
                if (matchSimpleGlob(pattern[p..], str[s..])) return true;
                s += 1;
            }
            return matchSimpleGlob(pattern[p..], str[s..]);
        } else if (pattern[p] == str[s]) {
            p += 1;
            s += 1;
        } else {
            return false;
        }
    }
    while (p < pattern.len and pattern[p] == '*') : (p += 1) {}
    return p == pattern.len and s == str.len;
}

fn toolGlob(allocator: Allocator, args: std.json.Value) ![]const u8 {
    const obj = args.object;
    const pattern = obj.get("pat").?.string;
    const base_path = if (obj.get("path")) |v| v.string else ".";

    var result: std.ArrayListUnmanaged(u8) = .empty;
    var dir = std.fs.cwd().openDir(base_path, .{ .iterate = true }) catch {
        return try allocator.dupe(u8, "none");
    };
    defer dir.close();

    var walker = dir.walk(allocator) catch {
        return try allocator.dupe(u8, "none");
    };
    defer walker.deinit();

    var files: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (files.items) |f| allocator.free(f);
        files.deinit(allocator);
    }

    while (walker.next() catch null) |entry| {
        if (entry.kind == .file) {
            if (matchGlob(pattern, entry.path)) {
                const full_path = if (std.mem.eql(u8, base_path, "."))
                    try allocator.dupe(u8, entry.path)
                else
                    try std.fmt.allocPrint(allocator, "{s}/{s}", .{ base_path, entry.path });
                try files.append(allocator, full_path);
            }
        }
    }

    if (files.items.len == 0) return try allocator.dupe(u8, "none");

    for (files.items, 0..) |path, i| {
        if (i > 0) try result.append(allocator, '\n');
        try result.appendSlice(allocator, path);
    }
    return try result.toOwnedSlice(allocator);
}

fn toolGrep(allocator: Allocator, args: std.json.Value) ![]const u8 {
    const obj = args.object;
    const pattern = obj.get("pat").?.string;
    const base_path = if (obj.get("path")) |v| v.string else ".";

    var result: std.ArrayListUnmanaged(u8) = .empty;
    var hits: usize = 0;

    var dir = std.fs.cwd().openDir(base_path, .{ .iterate = true }) catch {
        return try allocator.dupe(u8, "none");
    };
    defer dir.close();

    var walker = dir.walk(allocator) catch {
        return try allocator.dupe(u8, "none");
    };
    defer walker.deinit();

    while (walker.next() catch null) |entry| {
        if (entry.kind != .file or hits >= 50) continue;
        const file = dir.openFile(entry.path, .{}) catch continue;
        defer file.close();
        const content = file.readToEndAlloc(allocator, 1024 * 1024) catch continue;
        defer allocator.free(content);

        var line_num: usize = 1;
        var line_iter = std.mem.splitScalar(u8, content, '\n');
        while (line_iter.next()) |line| {
            if (hits >= 50) break;
            if (std.mem.indexOf(u8, line, pattern)) |_| {
                if (hits > 0) try result.append(allocator, '\n');
                try result.writer(allocator).print("{s}:{d}:{s}", .{ entry.path, line_num, line });
                hits += 1;
            }
            line_num += 1;
        }
    }

    if (hits == 0) return try allocator.dupe(u8, "none");
    return try result.toOwnedSlice(allocator);
}

fn toolBash(allocator: Allocator, args: std.json.Value) ![]const u8 {
    const obj = args.object;
    const cmd = obj.get("cmd").?.string;
    return runCommand(allocator, &.{ "/bin/sh", "-c", cmd });
}

const Tool = struct {
    name: []const u8,
    description: []const u8,
    params: []const ParamDef,
    func: *const fn (Allocator, std.json.Value) anyerror![]const u8,
};

const ParamDef = struct {
    name: []const u8,
    type_name: []const u8,
    required: bool,
};

const tools = [_]Tool{
    .{ .name = "read", .description = "Read file with line numbers (file path, not directory)", .params = &.{
        .{ .name = "path", .type_name = "string", .required = true },
        .{ .name = "offset", .type_name = "integer", .required = false },
        .{ .name = "limit", .type_name = "integer", .required = false },
    }, .func = toolRead },
    .{ .name = "write", .description = "Write content to file", .params = &.{
        .{ .name = "path", .type_name = "string", .required = true },
        .{ .name = "content", .type_name = "string", .required = true },
    }, .func = toolWrite },
    .{ .name = "edit", .description = "Replace old with new in file (old must be unique unless all=true)", .params = &.{
        .{ .name = "path", .type_name = "string", .required = true },
        .{ .name = "old", .type_name = "string", .required = true },
        .{ .name = "new", .type_name = "string", .required = true },
        .{ .name = "all", .type_name = "boolean", .required = false },
    }, .func = toolEdit },
    .{ .name = "glob", .description = "Find files by pattern, sorted by mtime", .params = &.{
        .{ .name = "pat", .type_name = "string", .required = true },
        .{ .name = "path", .type_name = "string", .required = false },
    }, .func = toolGlob },
    .{ .name = "grep", .description = "Search files for regex pattern", .params = &.{
        .{ .name = "pat", .type_name = "string", .required = true },
        .{ .name = "path", .type_name = "string", .required = false },
    }, .func = toolGrep },
    .{ .name = "bash", .description = "Run shell command", .params = &.{
        .{ .name = "cmd", .type_name = "string", .required = true },
    }, .func = toolBash },
};

fn runTool(allocator: Allocator, name: []const u8, args: std.json.Value) ![]const u8 {
    for (tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool.func(allocator, args);
    }
    return std.fmt.allocPrint(allocator, "error: unknown tool {s}", .{name});
}

fn buildToolsSchema(allocator: Allocator) !std.json.Value {
    var arr = std.json.Array.init(allocator);
    for (tools) |tool| {
        var properties = std.json.ObjectMap.init(allocator);
        var required = std.json.Array.init(allocator);
        for (tool.params) |param| {
            var prop = std.json.ObjectMap.init(allocator);
            try prop.put("type", .{ .string = param.type_name });
            try properties.put(param.name, .{ .object = prop });
            if (param.required) try required.append(.{ .string = param.name });
        }
        var input_schema = std.json.ObjectMap.init(allocator);
        try input_schema.put("type", .{ .string = "object" });
        try input_schema.put("properties", .{ .object = properties });
        try input_schema.put("required", .{ .array = required });
        var tool_obj = std.json.ObjectMap.init(allocator);
        try tool_obj.put("name", .{ .string = tool.name });
        try tool_obj.put("description", .{ .string = tool.description });
        try tool_obj.put("input_schema", .{ .object = input_schema });
        try arr.append(.{ .object = tool_obj });
    }
    return .{ .array = arr };
}

fn escapeForShell(allocator: Allocator, s: []const u8) ![]const u8 {
    var result: std.ArrayListUnmanaged(u8) = .empty;
    for (s) |c| {
        if (c == '\'') {
            try result.appendSlice(allocator, "'\\''");
        } else {
            try result.append(allocator, c);
        }
    }
    return try result.toOwnedSlice(allocator);
}

fn callApi(allocator: Allocator, messages: std.json.Value, system_prompt: []const u8) !std.json.Value {
    const api_key = posix.getenv("ANTHROPIC_API_KEY") orelse "";

    var request_obj = std.json.ObjectMap.init(allocator);
    try request_obj.put("model", .{ .string = model });
    try request_obj.put("max_tokens", .{ .integer = 8192 });
    try request_obj.put("system", .{ .string = system_prompt });
    try request_obj.put("messages", messages);
    try request_obj.put("tools", try buildToolsSchema(allocator));

    const json_str = std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = request_obj }, .{}) catch return error.JsonFailed;
    defer allocator.free(json_str);

    const escaped_json = try escapeForShell(allocator, json_str);
    defer allocator.free(escaped_json);

    const curl_cmd = try std.fmt.allocPrint(allocator,
        \\curl -s -X POST "{s}" -H "Content-Type: application/json" -H "x-api-key: {s}" -H "anthropic-version: 2023-06-01" -d '{s}'
    , .{ api_url, api_key, escaped_json });
    defer allocator.free(curl_cmd);

    const response_body = runCommand(allocator, &.{ "/bin/sh", "-c", curl_cmd }) catch |err| {
        print("{s}Error running curl: {}{s}\n", .{ Color.red, err, Color.reset });
        return error.CurlFailed;
    };
    defer allocator.free(response_body);

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, response_body, .{}) catch |err| {
        print("{s}Error parsing JSON: {}{s}\nResponse: {s}\n", .{ Color.red, err, Color.reset, response_body });
        return error.ParseFailed;
    };
    return parsed.value;
}

fn getSeparator(allocator: Allocator) ![]const u8 {
    const width: usize = blk: {
        var winsize: posix.winsize = undefined;
        const rc = posix.system.ioctl(posix.STDOUT_FILENO, posix.T.IOCGWINSZ, @intFromPtr(&winsize));
        if (rc == 0) break :blk @min(winsize.col, 80);
        break :blk 80;
    };
    var result: std.ArrayListUnmanaged(u8) = .empty;
    try result.appendSlice(allocator, Color.dim);
    for (0..width) |_| try result.appendSlice(allocator, "\xe2\x94\x80");
    try result.appendSlice(allocator, Color.reset);
    return try result.toOwnedSlice(allocator);
}

fn renderMarkdown(allocator: Allocator, text: []const u8) ![]const u8 {
    var result: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (i + 1 < text.len and text[i] == '*' and text[i + 1] == '*') {
            const start = i + 2;
            var end = start;
            while (end + 1 < text.len) {
                if (text[end] == '*' and text[end + 1] == '*') break;
                end += 1;
            }
            if (end + 1 < text.len) {
                try result.appendSlice(allocator, Color.bold);
                try result.appendSlice(allocator, text[start..end]);
                try result.appendSlice(allocator, Color.reset);
                i = end + 2;
                continue;
            }
        }
        try result.append(allocator, text[i]);
        i += 1;
    }
    return try result.toOwnedSlice(allocator);
}

pub fn main() !void {
    var gpa: std.heap.GeneralPurposeAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const backing_allocator = gpa.allocator();

    // Arena for all JSON allocations - freed all at once on exit
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const cwd = std.fs.cwd().realpathAlloc(backing_allocator, ".") catch ".";
    defer backing_allocator.free(cwd);

    print("{s}nanocode{s} | {s}{s} | {s}{s}\n\n", .{ Color.bold, Color.reset, Color.dim, model, cwd, Color.reset });

    const system_prompt = try std.fmt.allocPrint(backing_allocator, "Concise coding assistant. cwd: {s}", .{cwd});
    defer backing_allocator.free(system_prompt);

    var messages = std.json.Array.init(allocator);

    var input_buf: [4096]u8 = undefined;

    while (true) {
        const separator = try getSeparator(allocator);
        defer allocator.free(separator);
        print("{s}\n{s}{s}\xe2\x9d\xaf{s} ", .{ separator, Color.bold, Color.blue, Color.reset });

        const input = readLine(&input_buf) orelse break;
        const trimmed = std.mem.trim(u8, input, " \t\r\n");
        if (trimmed.len == 0) continue;

        print("{s}\n", .{separator});

        if (std.mem.eql(u8, trimmed, "/q") or std.mem.eql(u8, trimmed, "exit")) break;
        if (std.mem.eql(u8, trimmed, "/c")) {
            // Reset arena to free all accumulated JSON memory
            _ = arena.reset(.retain_capacity);
            messages = std.json.Array.init(allocator);
            print("{s}\xe2\x8f\xba Cleared conversation{s}\n", .{ Color.green, Color.reset });
            continue;
        }

        var user_msg = std.json.ObjectMap.init(allocator);
        try user_msg.put("role", .{ .string = "user" });
        try user_msg.put("content", .{ .string = try allocator.dupe(u8, trimmed) });
        try messages.append(.{ .object = user_msg });

        while (true) {
            const response = callApi(allocator, .{ .array = messages }, system_prompt) catch break;
            const content_blocks = response.object.get("content").?.array;
            var tool_results = std.json.Array.init(allocator);

            for (content_blocks.items) |block| {
                const block_type = block.object.get("type").?.string;
                if (std.mem.eql(u8, block_type, "text")) {
                    const text = block.object.get("text").?.string;
                    const rendered = try renderMarkdown(allocator, text);
                    defer allocator.free(rendered);
                    print("\n{s}\xe2\x8f\xba{s} {s}\n", .{ Color.cyan, Color.reset, rendered });
                }
                if (std.mem.eql(u8, block_type, "tool_use")) {
                    const tool_name = block.object.get("name").?.string;
                    const tool_input = block.object.get("input").?;
                    const tool_id = block.object.get("id").?.string;

                    var arg_preview: []const u8 = "";
                    var iter = tool_input.object.iterator();
                    if (iter.next()) |entry| {
                        arg_preview = switch (entry.value_ptr.*) {
                            .string => |s| s,
                            else => "",
                        };
                    }
                    const preview_len = @min(arg_preview.len, 50);
                    print("\n{s}\xe2\x8f\xba {c}{s}{s}({s}{s}{s})\n", .{
                        Color.green, std.ascii.toUpper(tool_name[0]), tool_name[1..], Color.reset,
                        Color.dim, arg_preview[0..preview_len], Color.reset,
                    });

                    const result = try runTool(allocator, tool_name, tool_input);
                    defer allocator.free(result);

                    var line_iter = std.mem.splitScalar(u8, result, '\n');
                    const first_line = line_iter.next() orelse "";
                    const preview_result_len = @min(first_line.len, 60);
                    var extra_lines: usize = 0;
                    while (line_iter.next()) |_| extra_lines += 1;

                    print("  {s}\xe2\x8e\xbf  {s}", .{ Color.dim, first_line[0..preview_result_len] });
                    if (extra_lines > 0) print(" ... +{d} lines", .{extra_lines})
                    else if (first_line.len > 60) print("...", .{});
                    print("{s}\n", .{Color.reset});

                    var tool_result = std.json.ObjectMap.init(allocator);
                    try tool_result.put("type", .{ .string = "tool_result" });
                    try tool_result.put("tool_use_id", .{ .string = tool_id });
                    try tool_result.put("content", .{ .string = try allocator.dupe(u8, result) });
                    try tool_results.append(.{ .object = tool_result });
                }
            }

            var assistant_msg = std.json.ObjectMap.init(allocator);
            try assistant_msg.put("role", .{ .string = "assistant" });
            try assistant_msg.put("content", .{ .array = try content_blocks.clone() });
            try messages.append(.{ .object = assistant_msg });

            if (tool_results.items.len == 0) break;

            var tool_msg = std.json.ObjectMap.init(allocator);
            try tool_msg.put("role", .{ .string = "user" });
            try tool_msg.put("content", .{ .array = tool_results });
            try messages.append(.{ .object = tool_msg });
        }
        print("\n", .{});
    }
}
