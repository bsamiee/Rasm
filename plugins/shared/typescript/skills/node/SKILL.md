---
name: node
description: Use when writing or configuring TypeScript for Node, covering execution, ESM manifests, tsconfig presets, builds, V8 globals, host compatibility, node built-ins, CLI flags, and @effect/platform-node layers.
---

# [TYPESCRIPT_NODE]

Runtime execution, package manifests, V8 host limits, `node:*` built-ins, CLI flags, and `@effect/platform-node` layers for TypeScript on Node.

Use `typescript:coding` for Effect and Schema patterns, `typescript:effect` for data, AI, and process modules, `typescript:transport` for HTTP, RPC, sockets, and GraphQL, and `typescript:debugging` for profiling and inspector diagnostics.

[REFERENCES]:
- [01]-[PACKAGES_AND_BUILD](references/packages-and-build.md): Source-first ESM manifests, `tsconfig`, Rolldown, Vite, `node:sea`
- [02]-[V8_AND_HOSTS](references/v8-and-hosts.md): Live V8 globals, absent `esnext` traps, and multi-host capability matrix
- [03]-[BUILTINS](references/builtins.md): `node:sqlite`, `node:ffi`, `node:vfs`, `node:zlib`, `node:crypto`, and built-in modules
- [04]-[FLAGS_AND_RUNTIME](references/flags-and-runtime.md): Process timeouts, `--config-file`, permission gates, and ECMA-426 source maps
- [05]-[PLATFORM_NODE](references/platform-node.md): `@effect/platform-node/*` subpaths, layer boundaries, and HTTP engines

## [01]-[DECISION_ROUTE]

| [INDEX] | [NEED]                                         | [SOURCE]                     |
| :-----: | :--------------------------------------------- | :--------------------------- |
|  [01]   | Effect service for OS, HTTP, sockets, crypto   | `@effect/platform-node/*`    |
|  [02]   | Native SQLite, ZIP, Zstd, VFS, FFI, SEA, bench | `node:*` built-in module     |
|  [03]   | Portable date, encoding, error guards          | Core `effect` modules        |
|  [04]   | Node-only math, iterators, regex, disposables  | Live V8 globals              |
|  [05]   | Package entry, compiler preset, bundle target  | Manifest and `tsconfig` pair |

## [02]-[ENTRY_SEQUENCE]

- Separate shared contracts from host entry points before adding `node:*` specifiers or V8-only globals
- Declare source-first ESM subpaths in `package.json` and inherit shared `tsconfig` presets before writing modules
- Compose `@effect/platform-node/*` subpath layers at the process root and reserve `node:*` handles for primitives without a platform service
- Configure timeout, permission, and source-map flags before running production processes or batch jobs
