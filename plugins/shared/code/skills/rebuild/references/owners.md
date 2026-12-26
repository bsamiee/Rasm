# [OWNERS]

Start with the declaration that supplies the value or performs the operation. Use the release, features, and patches the target resolves. A package cache can hold several versions under the same name.

| [INDEX] | [FOUND]                                                   | [READ]                                                          |
| :-----: | :-------------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | Behavior recalled from a different release                 | Selected declaration, implementation, and local patches         |
|  [02]   | Current imports lack a capability                          | Language and runtime facilities, sibling modules, package catalog |
|  [03]   | Search by the caller's terms finds nothing                 | Module index, related types, constructors, and extension members |
|  [04]   | Public entry point forwards an operation                   | Re-exports and the underlying declaration                        |
|  [05]   | Signature leaves a limit or failure mode unclear           | Member documentation and source for that case                   |

## [01]-[TYPESCRIPT]

Follow the consuming project's package link and the export conditions for its runtime. Read the declarations for the selected subpath, including renamed exports and host augmentations. For Effect, look for domain operations in the relevant submodule and platform package.

Read `patchedDependencies` from the workspace or the file selected by `include` when installed behavior differs from the published API.

## [02]-[PYTHON]

Use the interpreter and dependency groups of the root running the code. A host can supply its own interpreter and API. Follow package exports to the defining submodule. Compiled modules often publish signatures in `.pyi` stubs.

`pydoc` for a package can omit submodule members. Search the selected distribution's source and stubs directly, including files ignored under `.venv`.

## [03]-[CSHARP]

Use `project.assets.json` for the selected framework, resolved package, and assembly. Conditional MSBuild items can override a central version. Distinguish a direct reference from a pin on a transitive dependency.

Find BCL members in the selected reference pack. Follow extension members and imported static methods outside the receiver type. Inspect the assembly when XML documentation omits a public type and the generated partial declaration when a generator supplies a member.

## [04]-[RUST]

Follow `core`, `alloc`, and `std` at the selected toolchain. Resolve a dependency through the consuming package and its enabled features. `Cargo.lock` can list multiple releases of one crate.

Follow facade re-exports to the defining crate, trait methods to the trait, derives to the proc-macro crate, and conditional implementations to their bounds.

## [05]-[SWIFT]

Use the SDK and target selected by the build. Read Swift overlays alongside the Clang interface, including submodules. A synthesized interface can omit Swift-only declarations.

Follow a package product to the modules in the resolved checkout and their re-exports. For a private framework, compare the module map and umbrella header with the exports of the framework it links.

## [06]-[CPP]

Follow the selected compiler's standard library through its `std` module and headers. For vcpkg, read the manifest features and ports at the selected baseline. Search the port catalog when the declared dependencies lack the operation.

Use `cpp:unreal` for engine members of code running inside Unreal Engine.
