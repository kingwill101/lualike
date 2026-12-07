# lualike Zig runtime playground

This is a browser copy of the lualike playground configured to use the
portable `lualike_rt` Wasm VM instead of the Dart interpreter.

The browser entrypoint is intentionally a first build probe for the native
runtime's WebAssembly path. It keeps the existing editor and examples while
changing only the execution backend and host I/O wiring.

## Try the Web build

From this directory:

```sh
dart pub get
sh tool/build_web.sh
```

This builds both the portable Zig VM asset and the browser Dart entrypoint.
Serve the playground directory with a static Web server and open
`web/index.html`.

The corresponding Zig probe now has a separate portable entrypoint:

```sh
cd ..
zig build wasm -Dllvm=true
```

This produces `../zig-out/bin/lualike_rt_wasm.wasm`. The normal package root
still builds the native/source session and its libc-backed providers; the
`wasm` step instead uses `src/wasm.zig`, which excludes those providers.

The browser Dart layer loads `lualike_rt_wasm.wasm` through
`package:lualike_rt/web.dart` and invokes the exported session ABI directly
through Dart's `dart:js_interop` WebAssembly API. This path intentionally does
not import `dart:ffi`.

The portable browser host now includes an in-memory filesystem and output
service. `io.open`, `write`, `read`, `close`, and `lines` work inside the
persistent Wasm session. Native filesystem and process providers remain
excluded from the browser target.

The native playground copy is still useful while that boundary is completed:
its Dart analyzer passes, and its runtime construction already uses
`ZigLuaRuntime(mode: EngineMode.luaBytecode)`.
