//! Module/package library for the source interpreter.
//!
//! The package tables track loaded and preloaded modules and delegate source
//! reads to the source runtime's file/search-path implementation. Module
//! values remain owned by the source environment and are cached by name.
const std = @import("std");

pub fn Library(comptime Core: type) type {
    return struct {
        const State = Core.State;
        const Value = Core.Value;

        const module_names = [_][]const u8{
            "string", "math", "table", "io", "os", "debug", "utf8", "coroutine",
        };

        const Context = struct {
            package: Value,
            loaded: Value,
            preload: Value,
            modules: [module_names.len]Value,
        };

        fn setField(table: *Value, name: []const u8, value: *const Value) void {
            var key = Core.nilV();
            Core.pushStr(&key, name);
            defer Core.release(key);
            Core.lualike_settable(null, table, &key, value);
        }

        fn setString(table: *Value, name: []const u8, text: []const u8) void {
            var value = Core.nilV();
            Core.pushStr(&value, text);
            defer Core.release(value);
            setField(table, name, &value);
        }

        fn getField(table: *const Value, name: []const u8) Value {
            var key = Core.nilV();
            Core.pushStr(&key, name);
            defer Core.release(key);
            var value = Core.nilV();
            Core.lualike_gettable(null, &value, table, &key);
            return value;
        }

        fn moduleIndex(name: []const u8) ?usize {
            for (module_names, 0..) |module_name, index| {
                if (std.mem.eql(u8, module_name, name)) return index;
            }
            return null;
        }

        pub fn open(state: *State) void {
            if (state.package_context != null) return;
            const context = Core.Alloc.create(Context) catch return;
            context.* = .{
                .package = Core.nilV(),
                .loaded = Core.nilV(),
                .preload = Core.nilV(),
                .modules = [_]Value{Core.nilV()} ** module_names.len,
            };
            Core.lualike_newtable(&context.package);
            Core.lualike_newtable(&context.loaded);
            Core.lualike_newtable(&context.preload);

            for (module_names, 0..) |name, index| {
                context.modules[index] = getField(&state.globals, name);
                setField(&context.loaded, name, &context.modules[index]);
            }

            setField(&context.loaded, "package", &context.package);

            setField(&context.package, "loaded", &context.loaded);
            setField(&context.package, "preload", &context.preload);
            setString(&context.package, "path", "?.lua;?/init.lua");
            setString(&context.package, "cpath", "?.so");
            setString(&context.package, "config", "/\n;\n?\n!\n-\n");

            setField(&state.globals, "package", &context.package);
            state.package_context = context;
        }

        pub fn deinit(state: *State) void {
            const raw = state.package_context orelse return;
            const context: *Context = @ptrCast(@alignCast(raw));
            // Break package.loaded.package -> package -> package.loaded before
            // releasing the per-state registry and public globals.
            var nil = Core.nilV();
            setField(&context.loaded, "package", &nil);
            Core.release(context.package);
            Core.release(context.loaded);
            Core.release(context.preload);
            for (context.modules) |module| Core.release(module);
            Core.Alloc.destroy(context);
            state.package_context = null;
        }

        pub fn stdRequire(
            state: *State,
            args: [*]Value,
            n: i32,
            results: [*]Value,
            _: i32,
            result_count: *i32,
        ) callconv(.c) void {
            if (n < 1 or args[0].type != .string or args[0].payload.s == null) {
                Core.setErrorBytes(state, "module name must be a string");
                Core.lualike_pushnil(&results[0]);
                result_count.* = 1;
                return;
            }
            const name_string = args[0].payload.s.?;
            const name = name_string.data[0..name_string.len];
            const index = moduleIndex(name) orelse {
                const message = std.fmt.allocPrint(
                    Core.Alloc,
                    "module '{s}' not found: no field package.preload['{s}']; file/module loading requires a host provider",
                    .{ name, name },
                ) catch {
                    Core.setErrorBytes(state, "module not found; file/module loading requires a host provider");
                    Core.lualike_pushnil(&results[0]);
                    result_count.* = 1;
                    return;
                };
                defer Core.Alloc.free(message);
                Core.setErrorBytes(state, message);
                Core.lualike_pushnil(&results[0]);
                result_count.* = 1;
                return;
            };
            const raw = state.package_context orelse {
                Core.setErrorBytes(state, "package library is not initialized");
                Core.lualike_pushnil(&results[0]);
                result_count.* = 1;
                return;
            };
            const context: *Context = @ptrCast(@alignCast(raw));
            Core.lualike_copy(&results[0], &context.modules[index]);
            result_count.* = 1;
        }

        test "require returns canonical built-ins, caches per state, and rejects unknown modules" {
            const first = Core.lualike_newstate() orelse return error.NoState;
            defer Core.lualike_freestate(first);
            const second = Core.lualike_newstate() orelse return error.NoState;
            defer Core.lualike_freestate(second);

            var name = Core.nilV();
            Core.lualike_pushcstring(&name, first, @ptrCast(@constCast("string")));
            defer Core.release(name);
            var args = [_]Value{name};
            var first_result = [_]Value{Core.nilV()};
            var repeated_result = [_]Value{Core.nilV()};
            var second_result = [_]Value{Core.nilV()};
            defer Core.release(first_result[0]);
            defer Core.release(repeated_result[0]);
            defer Core.release(second_result[0]);
            var count: i32 = 0;

            stdRequire(first, &args, 1, &first_result, 1, &count);
            try std.testing.expectEqual(@as(i32, 1), count);
            try std.testing.expectEqual(Core.Type.table, first_result[0].type);

            stdRequire(first, &args, 1, &repeated_result, 1, &count);
            try std.testing.expectEqual(first_result[0].payload.t, repeated_result[0].payload.t);
            stdRequire(second, &args, 1, &second_result, 1, &count);
            try std.testing.expect(second_result[0].payload.t != first_result[0].payload.t);

            // Re-opening libraries keeps this state's package registry and module identity.
            Core.lualike_openlibs(first);
            var after_reopen = [_]Value{Core.nilV()};
            defer Core.release(after_reopen[0]);
            stdRequire(first, &args, 1, &after_reopen, 1, &count);
            try std.testing.expectEqual(first_result[0].payload.t, after_reopen[0].payload.t);

            var package_table = getField(&first.globals, "package");
            defer Core.release(package_table);
            var replacement_cache = Core.nilV();
            Core.lualike_newtable(&replacement_cache);
            defer Core.release(replacement_cache);
            setField(&package_table, "loaded", &replacement_cache);
            stdRequire(first, &args, 1, &after_reopen, 1, &count);
            try std.testing.expectEqual(first_result[0].payload.t, after_reopen[0].payload.t);

            var unknown = Core.nilV();
            Core.lualike_pushcstring(&unknown, first, @ptrCast(@constCast("outside-module")));
            defer Core.release(unknown);
            args[0] = unknown;
            stdRequire(first, &args, 1, &after_reopen, 1, &count);
            try std.testing.expectEqual(@as(i32, 1), first.err);
            try std.testing.expect(std.mem.indexOf(u8, std.mem.sliceTo(&first.msg, 0), "host provider") != null);
        }
    };
}
