//! Package library for the typed bytecode VM.
//!
//! Owns the module registry helpers (`package.loaded`, `package.preload`),
//! search paths, searchers, and the `require` implementation. Lua-file loading
//! uses the configured module provider or the standalone Zig filesystem.
const std = @import("std");
const builtin = @import("builtin");
const wire = @import("../../testing/tripwire.zig").module(enum { require_results, loadlib_results }, error{OutOfMemory});

fn chunkBody(bytes: []const u8) []const u8 {
    const body = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    if (body.len == 0 or body[0] != '#') return body;
    const newline = std.mem.indexOfScalar(u8, body, '\n') orelse return "";
    if (std.mem.startsWith(u8, body[newline + 1 ..], "\x1b")) return body[newline + 1 ..];
    return body[newline..];
}

pub fn Library(comptime Core: type) type {
    return struct {
        const Value = Core.Constant;
        const Table = Core.Table;
        const Context = Core.NativeContext;

        pub const default_path = "?.lua;?/init.lua";
        pub const default_cpath = "?.so";
        pub const config = "/\n;\n?\n!\n-\n";

        const Outcome = union(enum) {
            absent,
            found: struct { loader: Value, data: Value },
            missing: []const u8,
        };

        fn fail(ctx: *Context, message: []const u8) anyerror {
            ctx.environment.setError(.{ .string = message }) catch |err| return err;
            return error.LuaError;
        }

        fn one(ctx: *Context, value: Value) ![]const Value {
            try ctx.output.append(ctx.environment.heap(), value);
            return ctx.output.items;
        }

        fn moduleName(ctx: *Context, args: []const Value) ![]const u8 {
            if (args.len == 0 or args[0] != .string)
                return fail(ctx, "bad argument #1 (string expected)");
            return args[0].string;
        }

        fn packageTable(ctx: *Context) !*Table {
            const package = (try ctx.environment.globalTable()).get(.{ .string = "package" });
            if (package != .table) return error.PackageNotInitialized;
            return package.table;
        }

        /// Cached module values keep string identity, but callers that escape a
        /// result into the execution arena get an owned copy like base require.
        fn resultValue(ctx: *Context, value: Value) !Value {
            return if (value == .string) .{ .string = try ctx.allocator.dupe(u8, value.string) } else value;
        }

        fn preloadSearch(ctx: *Context, name: []const u8) !Outcome {
            const loader = (try ctx.environment.preloadModules()).get(.{ .string = name });
            if (loader != .nil)
                return .{ .found = .{ .loader = loader, .data = .{ .string = ":preload:" } } };
            return .{ .missing = try std.fmt.allocPrint(
                ctx.allocator,
                "no field package.preload['{s}']",
                .{name},
            ) };
        }

        fn searchPathIn(
            ctx: *Context,
            name: []const u8,
            path: []const u8,
            sep: []const u8,
            rep: []const u8,
            comptime read_contents: bool,
        ) !struct { found: ?[]const u8, tried: []const u8, contents: ?[]const u8 } {
            const allocator = ctx.allocator;
            const replaced = if (sep.len == 0)
                try allocator.dupe(u8, name)
            else
                try std.mem.replaceOwned(u8, allocator, name, sep, rep);
            var tried: std.ArrayList(u8) = .empty;
            errdefer tried.deinit(allocator);
            var found: ?[]const u8 = null;
            var contents: ?[]const u8 = null;
            var templates = std.mem.splitScalar(u8, path, ';');
            while (templates.next()) |template| {
                const filename = try std.mem.replaceOwned(u8, allocator, template, "?", replaced);
                if (try ctx.environment.readHostFile(allocator, filename, Core.max_chunk_bytes)) |bytes| {
                    contents = bytes;
                    found = filename;
                    break;
                }
                if (!ctx.environment.provides(.module_file)) {
                    if (read_contents) {
                        contents = if (comptime builtin.os.tag == .freestanding) null else @import("files.zig").readFile(allocator, filename, Core.max_chunk_bytes) catch |err| {
                            return .{ .found = null, .contents = null, .tried = try std.fmt.allocPrint(
                                allocator,
                                "error loading module '{s}' from file '{s}': {s}",
                                .{ name, filename, @errorName(err) },
                            ) };
                        };
                    }
                    if (if (read_contents) contents != null else if (comptime builtin.os.tag == .freestanding) false else @import("files.zig").exists(allocator, filename)) {
                        found = filename;
                        break;
                    }
                }
                if (tried.items.len > 0) try tried.appendSlice(allocator, "\n\t");
                try tried.appendSlice(allocator, "no file '");
                try tried.appendSlice(allocator, filename);
                try tried.appendSlice(allocator, "'");
            }
            return .{ .found = found, .contents = contents, .tried = try tried.toOwnedSlice(allocator) };
        }

        fn luaSearch(ctx: *Context, name: []const u8) !Outcome {
            const package = try packageTable(ctx);
            const path = package.get(.{ .string = "path" });
            if (path != .string) return .{ .missing = "package.path is not set" };
            const search = try searchPathIn(ctx, name, path.string, ".", "/", true);
            const filename = search.found orelse return .{ .missing = search.tried };
            const source = search.contents.?;
            switch (try @import("base.zig").Library(Core).compileChunk(ctx, chunkBody(source), try std.fmt.allocPrint(ctx.allocator, "@{s}", .{filename}), null)) {
                .failure => |message| return .{ .missing = try std.fmt.allocPrint(
                    ctx.allocator,
                    "error loading module '{s}' from file '{s}':\n\t{s}",
                    .{ name, filename, message },
                ) },
                .function => |loader| return .{ .found = .{
                    .loader = loader,
                    .data = .{ .string = filename },
                } },
            }
        }

        fn cSearch(ctx: *Context, name: []const u8) !Outcome {
            const path = (try packageTable(ctx)).get(.{ .string = "cpath" });
            if (path != .string) return fail(ctx, "'package.cpath' must be a string");
            const search = try searchPathIn(ctx, name, path.string, ".", "/", false);
            const filename = search.found orelse return .{ .missing = search.tried };
            return fail(ctx, try std.fmt.allocPrint(ctx.allocator, "error loading module from file '{s}': dynamic libraries not supported", .{filename}));
        }

        fn cRootSearch(ctx: *Context, name: []const u8) !Outcome {
            const dot = std.mem.indexOfScalar(u8, name, '.') orelse return .absent;
            return cSearch(ctx, name[0..dot]);
        }

        fn knownSearcher(searcher: Value) ?*const fn (*Context, []const u8) anyerror!Outcome {
            if (searcher != .native) return null;
            if (searcher.native == preloadSearcher) return preloadSearch;
            if (searcher.native == luaSearcher) return luaSearch;
            if (searcher.native == cSearcher) return cSearch;
            if (searcher.native == cRootSearcher) return cRootSearch;
            return null;
        }

        fn preloadSearcher(ctx: *Context, args: []const Value) anyerror![]const Value {
            const name = try moduleName(ctx, args);
            return switch (try preloadSearch(ctx, name)) {
                .absent => ctx.output.items,
                .found => |found| blk: {
                    try ctx.output.appendSlice(ctx.environment.heap(), &.{ found.loader, found.data });
                    break :blk ctx.output.items;
                },
                .missing => |message| one(ctx, .{ .string = message }),
            };
        }

        fn luaSearcher(ctx: *Context, args: []const Value) anyerror![]const Value {
            const name = try moduleName(ctx, args);
            return switch (try luaSearch(ctx, name)) {
                .absent => ctx.output.items,
                .found => |found| blk: {
                    try ctx.output.appendSlice(ctx.environment.heap(), &.{ found.loader, found.data });
                    break :blk ctx.output.items;
                },
                .missing => |message| one(ctx, .{ .string = message }),
            };
        }

        fn cSearcher(ctx: *Context, args: []const Value) anyerror![]const Value {
            const name = try moduleName(ctx, args);
            return switch (try cSearch(ctx, name)) {
                .missing => |message| one(ctx, .{ .string = message }),
                .absent => ctx.output.items,
                .found => unreachable,
            };
        }

        fn cRootSearcher(ctx: *Context, args: []const Value) anyerror![]const Value {
            const name = try moduleName(ctx, args);
            return switch (try cRootSearch(ctx, name)) {
                .missing => |message| one(ctx, .{ .string = message }),
                .absent => ctx.output.items,
                .found => unreachable,
            };
        }

        fn requireModule(ctx: *Context, args: []const Value) anyerror![]const Value {
            const name = try moduleName(ctx, args);
            const cache = try ctx.environment.loadedModules();
            const cached = cache.get(.{ .string = name });
            if (Core.truthy(cached)) return one(ctx, try resultValue(ctx, cached));

            // Searchers and loaders can perform I/O and mutate the session.
            try wire.check(.require_results);
            try ctx.output.ensureUnusedCapacity(ctx.environment.heap(), 2);
            const package = try packageTable(ctx);
            const searchers = package.get(.{ .string = "searchers" });
            if (searchers != .table) return fail(ctx, "'package.searchers' must be a table");
            const roots = if (ctx.execution != null) try ctx.root(&.{searchers}) else null;
            defer if (roots) |r| r.deinit();
            var scratch = std.heap.ArenaAllocator.init(ctx.allocator);
            defer scratch.deinit();
            var lookup = ctx.*;
            lookup.allocator = scratch.allocator();
            var messages: std.ArrayList(u8) = .empty;
            defer messages.deinit(ctx.allocator);
            if (searchers == .table) {
                var index: i64 = 1;
                while (true) : (index += 1) {
                    const searcher = searchers.table.get(.{ .integer = index });
                    if (searcher == .nil) break;
                    const outcome: Outcome = if (knownSearcher(searcher)) |search|
                        try search(&lookup, name)
                    else blk: {
                        var results: std.ArrayList(Value) = .empty;
                        defer results.deinit(ctx.environment.heap());
                        try ctx.callAll(searcher, &.{args[0]}, &results);
                        if (results.items.len == 0) continue;
                        const result = results.items[0];
                        if (result == .string) break :blk .{ .missing = result.string };
                        if (result == .function or result == .native)
                            break :blk .{ .found = .{ .loader = result, .data = if (results.items.len > 1) results.items[1] else .nil } };
                        continue;
                    };
                    switch (outcome) {
                        .absent => continue,
                        .found => |found| {
                            const data = try ctx.environment.ownValue(found.data);
                            const held = try ctx.root(&.{ found.loader, data });
                            defer held.deinit();
                            const returned = try ctx.callOne(found.loader, &.{ args[0], data });
                            if (returned != .nil) try cache.set(.{ .string = name }, returned);
                            if (cache.get(.{ .string = name }) == .nil)
                                try cache.set(.{ .string = name }, .{ .boolean = true });
                            const module = cache.get(.{ .string = name });
                            ctx.output.appendSliceAssumeCapacity(&.{ module, data });
                            return ctx.output.items;
                        },
                        .missing => |message| {
                            try messages.appendSlice(ctx.allocator, "\n\t");
                            try messages.appendSlice(ctx.allocator, message);
                        },
                    }
                }
            }
            const message = try std.fmt.allocPrint(
                scratch.allocator(),
                "module '{s}' not found:{s}",
                .{ name, messages.items },
            );
            return fail(ctx, message);
        }

        fn searchPath(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len < 2 or args[0] != .string or args[1] != .string)
                return fail(ctx, "bad argument to 'searchpath' (string expected)");
            const sep = if (args.len > 2 and args[2] == .string) args[2].string else ".";
            const rep = if (args.len > 3 and args[3] == .string) args[3].string else "/";
            const search = try searchPathIn(ctx, args[0].string, args[1].string, sep, rep, false);
            if (search.found) |filename| return one(ctx, .{ .string = filename });
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .nil, .{ .string = search.tried },
            });
            return ctx.output.items;
        }

        fn loadLib(ctx: *Context, args: []const Value) anyerror![]const Value {
            if (args.len < 2 or args[0] != .string or args[1] != .string) return fail(ctx, "loadlib requires a path and symbol name");
            try wire.check(.loadlib_results);
            try ctx.output.ensureUnusedCapacity(ctx.environment.heap(), 3);
            const env = ctx.environment;
            const contents = try env.readHostFile(ctx.allocator, args[0].string, Core.max_chunk_bytes);
            defer if (contents) |bytes| ctx.allocator.free(bytes);
            const exists = contents != null or (!env.provides(.module_file) and
                (if (comptime builtin.os.tag == .freestanding) false else @import("files.zig").exists(ctx.allocator, args[0].string)));
            if (exists and std.mem.eql(u8, args[1].string, "*")) return one(ctx, .{ .boolean = true });
            try ctx.output.appendSlice(ctx.environment.heap(), &.{
                .nil, .{ .string = if (exists) "dynamic libraries not supported" else try std.fmt.allocPrint(ctx.allocator, "cannot load {s}", .{args[0].string}) }, .{ .string = if (exists) "init" else "absent" },
            });
            return ctx.output.items;
        }

        test "native Lua search retains file contents from the successful candidate" {
            var env: Core.Environment = .{ .allocator = std.testing.allocator };
            defer env.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var output: std.ArrayList(Value) = .empty;
            defer output.deinit(env.heap());
            var ctx: Context = .{ .environment = &env, .allocator = arena.allocator(), .output = &output };
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "mod.lua", .data = "return 42" });
            const path = try tmp.dir.realPathFileAlloc(std.testing.io, "mod.lua", ctx.allocator);
            const probe = try searchPathIn(&ctx, "mod", path, ".", "/", false);
            try std.testing.expectEqualStrings(path, probe.found.?);
            try std.testing.expect(probe.contents == null);
            const snapshot = try searchPathIn(&ctx, "mod", path, ".", "/", true);
            try tmp.dir.deleteFile(std.testing.io, "mod.lua");
            try std.testing.expectEqualStrings("return 42", snapshot.contents.?);
            const missing = try searchPathIn(&ctx, "mod", path, ".", "/", true);
            try std.testing.expect(missing.found == null);
            try std.testing.expect(std.mem.indexOf(u8, missing.tried, path) != null);
        }

        test "loadlib probes the module provider before considering native files" {
            const Provider = struct {
                calls: usize = 0,
                fn call(raw: *anyopaque, op: Core.Environment.Service, args: []const Value) anyerror!Value {
                    const self: *@This() = @ptrCast(@alignCast(raw));
                    self.calls += 1;
                    try std.testing.expectEqual(Core.Environment.Service.module_file, op);
                    return if (std.mem.eql(u8, args[0].string, "virtual.so")) .{ .string = "" } else .nil;
                }
            };
            var host: Provider = .{};
            var env: Core.Environment = .{
                .allocator = std.testing.allocator,
                .host = .{ .context = &host },
                .service_call = Provider.call,
                .service_mask = @as(u32, 1) << @intFromEnum(Core.Environment.Service.module_file),
            };
            defer env.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var output: std.ArrayList(Value) = .empty;
            defer output.deinit(env.heap());
            var ctx: Context = .{ .environment = &env, .allocator = arena.allocator(), .output = &output };
            const probe = [_]Value{ .{ .string = "virtual.so" }, .{ .string = "*" } };
            defer wire.reset();
            wire.errorAlways(.loadlib_results, error.OutOfMemory);
            try std.testing.expectError(error.OutOfMemory, loadLib(&ctx, &probe));
            try wire.end(.reset);
            try std.testing.expectEqual(0, host.calls);
            try std.testing.expect((try loadLib(&ctx, &probe))[0].boolean);
            output.clearRetainingCapacity();
            const symbol = try loadLib(&ctx, &.{ probe[0], .{ .string = "symbol" } });
            try std.testing.expect(symbol[0] == .nil);
            try std.testing.expectEqualStrings("init", symbol[2].string);
            output.clearRetainingCapacity();
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "local.so", .data = "" });
            const local: Value = .{ .string = try tmp.dir.realPathFileAlloc(std.testing.io, "local.so", ctx.allocator) };
            const miss = try loadLib(&ctx, &.{ local, probe[1] });
            try std.testing.expect(miss[0] == .nil);
            try std.testing.expectEqualStrings("absent", miss[2].string);
            env.service_mask = 0;
            output.clearRetainingCapacity();
            try std.testing.expect((try loadLib(&ctx, &.{ local, probe[1] }))[0].boolean);
            try std.testing.expectEqual(3, host.calls);
        }

        test "require reserves results before provider lookup and reads a virtual module once" {
            const Provider = struct {
                reads: usize = 0,
                fn call(raw: *anyopaque, op: Core.Environment.Service, args: []const Value) anyerror!Value {
                    const self: *@This() = @ptrCast(@alignCast(raw));
                    try std.testing.expectEqual(Core.Environment.Service.module_file, op);
                    try std.testing.expectEqualStrings("example.lua", args[0].string);
                    self.reads += 1;
                    return .{ .string = "return 42" };
                }
            };
            var provider: Provider = .{};
            var env: Core.Environment = .{
                .allocator = std.testing.allocator,
                .host = .{ .context = &provider },
                .service_call = Provider.call,
                .service_mask = @as(u32, 1) << @intFromEnum(Core.Environment.Service.module_file),
            };
            defer env.deinit();
            try Core.openLibraries(&env);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var output: std.ArrayList(Value) = .empty;
            defer output.deinit(env.heap());
            var ctx: Context = .{ .environment = &env, .allocator = arena.allocator(), .output = &output };
            defer wire.reset();
            wire.errorAlways(.require_results, error.OutOfMemory);
            try std.testing.expectError(error.OutOfMemory, requireModule(&ctx, &.{.{ .string = "example" }}));
            try wire.end(.reset);
            try std.testing.expectEqual(0, provider.reads);
            const chunk = try @import("../compiler.zig").compile(arena.allocator(), "local m, path = require('example'); return m == 42 and path == 'example.lua' and require('example') == m");
            const result = try Core.executeWithEnvironment(arena.allocator(), chunk.*, &env);
            try std.testing.expect(result.?.boolean);
            try std.testing.expectEqual(1, provider.reads);
        }

        pub fn install(env: *Core.Environment) !void {
            _ = try env.loadedModules();
            const package = (try env.globalTable()).get(.{ .string = "package" });
            if (package != .table) return error.PackageNotInitialized;
            const table = package.table;
            try table.set(.{ .string = "path" }, .{ .string = default_path });
            try table.set(.{ .string = "cpath" }, .{ .string = default_cpath });
            try table.set(.{ .string = "config" }, .{ .string = config });
            const searchers = try env.newTable();
            try searchers.set(.{ .integer = 1 }, .{ .native = preloadSearcher });
            try searchers.set(.{ .integer = 2 }, .{ .native = luaSearcher });
            try searchers.set(.{ .integer = 3 }, .{ .native = cSearcher });
            try searchers.set(.{ .integer = 4 }, .{ .native = cRootSearcher });
            try table.set(.{ .string = "searchers" }, .{ .table = searchers });
            try table.set(.{ .string = "searchpath" }, .{ .native = searchPath });
            try table.set(.{ .string = "loadlib" }, .{ .native = loadLib });
            try env.set("require", .{ .native = requireModule });
        }

        test "package exposes the Lua module registry fields" {
            const Vm = @import("../vm.zig");
            const std_test = @import("std");
            var env: Vm.Environment = .{ .allocator = std_test.testing.allocator };
            defer env.deinit();
            try @import("base.zig").Library(Vm).install(&env);
            try install(&env);
            const package = (try env.globalTable()).get(.{ .string = "package" });
            try std_test.testing.expect(package == .table);
            try std_test.testing.expectEqualStrings(default_path, package.table.get(.{ .string = "path" }).string);
            try std_test.testing.expectEqualStrings(config, package.table.get(.{ .string = "config" }).string);
            try std_test.testing.expect(package.table.get(.{ .string = "searchers" }) == .table);
            try std_test.testing.expect(package.table.get(.{ .string = "searchpath" }) == .native);
            try std_test.testing.expect(package.table.get(.{ .string = "loadlib" }) == .native);
            try std_test.testing.expect((try env.globalTable()).get(.{ .string = "require" }) == .native);
        }
    };
}
