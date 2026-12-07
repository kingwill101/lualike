# lualike_cli

`lualike_cli` is the normal lualike command entrypoint with an opt-in native
runtime branch. Without `--native-rt`, it uses the same command runner as the
`lualike` package. With `--native-rt`, it runs through `lualike_rt`.

```sh
dart run lualike_cli -e 'print("hello")'
dart run lualike_cli script.lua
dart run lualike_cli --native-rt -e 'print("hello")'
dart run lualike_cli --native-rt script.lua
```

Native binary chunks are detected automatically from the official `\x1bLua`
header. Multiple `-e` options run in order in the same native session before
the optional file.

The native runtime is incomplete and not a sandbox. Unsupported operations
produce an error and a nonzero exit status.
