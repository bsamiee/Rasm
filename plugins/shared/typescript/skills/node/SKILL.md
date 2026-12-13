---
name: node
description: Use when writing or configuring TypeScript for Node, covering execution, ESM manifests, tsconfig programs and runtime layers, builds, V8 globals, host compatibility, node built-ins, CLI flags, and @effect/platform-node layers.
---

# [TYPESCRIPT_NODE]

Node packages, runtime, and platform layers.

Use `typescript:coding` for Effect and Schema, `typescript:effect` for domain modules, `typescript:transport` for HTTP, RPC, sockets, and GraphQL, and `typescript:debugging` for runtime faults.

[REFERENCES]:
- [01]-[PACKAGES_AND_BUILD](references/packages-and-build.md): Source-first ESM manifests, `tsconfig`, Rolldown, Vite, `node:sea`
- [02]-[V8_AND_HOSTS](references/v8-and-hosts.md): Live V8 globals, absent `esnext` traps, and multi-host capability matrix
- [03]-[BUILTINS](references/builtins.md): `node:sqlite`, `node:ffi`, `node:vfs`, `node:zlib`, `node:crypto`, and built-in modules
- [04]-[FLAGS_AND_RUNTIME](references/flags-and-runtime.md): Timeouts, reports, `--config-file`, module flags, permission gates, and placement
- [05]-[PLATFORM_NODE](references/platform-node.md): `@effect/platform-node/*` subpaths, layer boundaries, and HTTP engines

## [01]-[DECISION_ROUTE]

Each need has one source, taken in this order:

| [INDEX] | [NEED]                                         | [SOURCE]                     |
| :-----: | :--------------------------------------------- | :--------------------------- |
|  [01]   | Date, encoding, or guard on every host         | Core `effect` modules        |
|  [02]   | Effect service for OS, HTTP, sockets, crypto   | `@effect/platform-node/*`    |
|  [03]   | Native SQLite, ZIP, Zstd, VFS, FFI, SEA, bench | `node:*` built-in module     |
|  [04]   | Math, iterators, regex, disposables on Node    | Live V8 globals              |
|  [05]   | Package entry, tsconfig program, bundle target | Manifest and `tsconfig` pair |

## [02]-[ENTRY_SEQUENCE]

1. Place Node-only code (`node:*`, V8-only globals, `Buffer`-bound dependencies) of a multi-host package in `<concept>.node.ts`
2. Declare ESM subpaths in `package.json`, extend root `tsconfig.base.json`, and state the program's `types` and `lib`
3. Compose `@effect/platform-node/*` layers once at the process entry
4. Set timeout, permission, and source map flags on the process that runs it
