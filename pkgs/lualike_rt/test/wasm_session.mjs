// Run after `zig build wasm`: node --test test/wasm_session.mjs
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';

test('persistent Wasm session: closures, files, formatting and diagnostics', async () => {
  const asset = new URL('../zig-out/bin/lualike_rt_wasm.wasm', import.meta.url);
  const { instance } = await WebAssembly.instantiate(await readFile(asset));
  const vm = instance.exports;
  const session = vm.lualike_wasm_session_create();
  assert.notEqual(session, 0);
  const text = field => {
    const size = vm[`lualike_wasm_session_${field}_length`](session);
    if (size === 0) return '';
    const ptr = vm[`lualike_wasm_session_${field}`](session);
    return new TextDecoder().decode(new Uint8Array(vm.memory.buffer, ptr, size));
  };
  function execute(bytes, entry) {
    const ptr = vm.lualike_wasm_alloc(bytes.length);
    try {
      if (bytes.length) new Uint8Array(vm.memory.buffer, ptr, bytes.length).set(bytes);
      const status = entry(session, ptr, bytes.length);
      if (status !== 0) throw Error(text('error'));
    } finally {
      vm.lualike_wasm_free(ptr, bytes.length);
    }
  }
  const run = source => execute(new TextEncoder().encode(source), vm.lualike_wasm_session_execute);
  try {
    run('');
    run('function greeting() return "hello" end');
    run('collectgarbage(); return greeting()');
    assert.equal(text('string'), 'hello');
    run(`return string.dump(function()
      function saved() return "saved in the binary chunk" end
    end)`);
    const binary = new Uint8Array(vm.memory.buffer,
      vm.lualike_wasm_session_string(session), vm.lualike_wasm_session_string_length(session)).slice();
    execute(binary, vm.lualike_wasm_session_execute_bytecode);
    run('collectgarbage(); return saved()');
    assert.equal(text('string'), 'saved in the binary chunk');
    run('return ""');
    assert.equal(vm.lualike_wasm_session_result_type(session), 3);
    assert.equal(text('string'), '');
    run('return 9007199254740993');
    assert.equal(vm.lualike_wasm_session_integer(session), 9007199254740993n);
    run(`
      local n = 0
      for k,v in pairs({a=2,b=3}) do n=n+v end
      assert(n == 5)
      local a = assert(io.open("data", "a"))
      local b = assert(io.open("data", "a"))
      a:write("a"); b:write("\\n\\nb"); b:close(); a:close()
      local r = assert(io.open("data", "r+"))
      assert(r:read(1) == "a")
      assert(r:read("L") == "\\n" and r:read("L") == "\\n")
      r:write("c"); assert(r:read("a") == ""); r:close()
      local w = assert(io.open("m.lua", "w"))
      w:write("return 42"); w:close()
      assert(loadfile("m.lua")() == 42 and require("m") == 42)
      return string.format("%.2f|%+d|%#x", 1.235, 3, 255)
    `);
    assert.equal(text('string'), '1.24|+3|0xff');
    assert.throws(() => run('print("before"); error("custom reason")'), /custom reason/);
    assert.equal(text('output'), 'before\n');
    assert.throws(() => run('local ='));
    assert.equal(text('output'), '');
  } finally {
    vm.lualike_wasm_session_destroy(session);
  }
});
