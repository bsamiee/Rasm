# [TYPESCRIPT]

Division of TypeScript into categories, pnpm workspace packages, modules, and folders, and the names each level exports.

Use [API design](../API.md) for what callers need from a package, [File organization](../FileOrganization.md) for rules every language shares, and [TypeScript](../TypeScript.md) for manifests, runtime configs, and publishing.

## [01]-[CATEGORIES]

Library paths read `libs/typescript/<category>/<package>/[<domain>/]<module>.ts`, and binding packages of one native library take that library's name.

## [02]-[PACKAGES]

Packages are pnpm workspace members, each an SDK an outside project installs:
- Subpaths, optional peers, and host suffixes confine a dependency or host to the modules importing it, so neither splits a package
- Build-tool plugins of one domain sit in its package as a `<tool>` module, suffixed `.node` where other hosts load the package
- Packages named for a build tool hold what plugins of every domain share
- Packages that can fail export one `<Package>Error` from root `errors.ts`, over a reason union callers recover from by case
- Reasons stay free of transport. Errors of an HTTP or RPC package implement Effect's `HttpServerRespondable`, which server boundaries answer with

| [INDEX] | [SMELL]                                         | [REBUILD]                                             |
| :-----: | :---------------------------------------------- | :---------------------------------------------------- |
|  [01]   | Package split to isolate one dependency or host | Subpath with an optional peer, or a `.node.ts` module |

## [03]-[ENTRY_FILES]

Libraries have no entry file, no `.` entry, and no index module, and the manifest `exports` map lists each public module at a subpath equal to its path:
- Consumers import each module by its subpath (`@<scope>/<package>/<path>`), loading that module and its imports alone
- Generated modules take subpaths like written ones, `types` and `default` conditions mapping each to the untracked output `codegen` writes
- Kinds folders a host loads through its own manifest (`executors.json`) take one wildcard subpath (`./<kinds>/*`)
- Products expose at `.` the one module their host loads by package name (`plugin.ts`), keeping registration alone
- Programs start at one `main.ts` composing layers into one `runMain` call or one default-exported host handler
- Products whose host names entry files in its manifest (extension `manifest.json`) take the role name the host documents (`service-worker.ts`)

| [INDEX] | [SMELL]                                                 | [REBUILD]                                                   |
| :-----: | :------------------------------------------------------ | :---------------------------------------------------------- |
|  [01]   | `index.ts`, `main.ts`, or `mod.ts` re-exporting modules | Deleted, each module in `exports` at its own subpath        |
|  [02]   | `.` entry in a library, generated ones included         | Subpath per public module                                   |
|  [03]   | Subpath naming a file of another stem                   | Subpath renamed to its file, or file renamed to its concept |

## [04]-[MODULES]

Each module has at most one export, the concept its callers use, and no type stands beside it. A second type is the concept itself under the one name both serve, or callers read it from the concept: a field of its schema, a row of its table, a member of its class. Where neither holds, the module is cut wrong.
- Concepts are a schema, a class with members acting on its instances, a service with its layers as statics, or a tagged union with its matcher
- Schemas are `const` values read as `typeof Page.Type`. Classes serve a schema with members, a brand, recursion, or a type consumers name
- Constructors, codecs and variants derive from their class (`Manifest.Json`)
- Derive input and result types from the public schema or operation so downstream declarations can name them
- Rebuild the operation and its callers together. Keep its private records local and remove redundant helpers
- Operations with no owner type a consumer names (a workflow across types) take the operation's name as export and file
- Package errors take `errors.ts`, one file name every package shares, in place of their export's name
- Modules a host loads by default export (config files, host plugins, program handlers) export by default, every other module by name

Keep related declarations together:

| [INDEX] | [SMELL]                                                              | [REBUILD]                                        |
| :-----: | :------------------------------------------------------------------- | :----------------------------------------------- |
|  [01]   | Object collecting module-level functions (`{ read, write }`, `a: b`) | Form of what its functions share                 |
|  [02]   | Destructured export of another value (`const { a } = B`)             | Readers import `B`                               |
|  [03]   | Default beside a named export of one value                           | One named export                                 |
|  [04]   | `export { a as b }`, `export * from`, re-export of an import         | Readers import from the declaring module         |
|  [05]   | Export named for a category (`Helpers`, `Actions`, `Utils`)          | Operation callers use                            |
|  [06]   | Extra exports hidden in a namespace or split into tiny files         | Rebuild the model and its callers                |
|  [07]   | Private class exposed as another class's static                      | Public schema or signature                       |
|  [08]   | Class of statics alone, never constructed                            | One operation or members of the type they act on |
|  [09]   | Class without members or brand, its type unnamed by consumers        | Schema value                                     |

Collected functions take the form of the first row naming what they share:

| [INDEX] | [SHARED]                                | [FORM]                                                                 |
| :-----: | :-------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | First argument this package declares    | Members of that value                                                  |
|  [02]   | First argument another package declares | View class constructed from it, or one function for a single operation |
|  [03]   | Services or settings                    | Service with its layers                                                |
|  [04]   | Another module's service, as its layers | Driver of that service                                                 |
|  [05]   | One operation with its constants        | Operation with constants as option defaults                            |
|  [06]   | One protocol, as its handlers           | One layer from its `toLayer`                                           |
|  [07]   | Tables one class reads                  | Fields or static schemas of that class                                 |

## [05]-[VISIBILITY]

Each scope has one mechanism:

| [INDEX] | [SCOPE]   | [MECHANISM]                                           |
| :-----: | :-------- | :---------------------------------------------------- |
|  [01]   | Instance  | `#name` class fields and methods                      |
|  [02]   | Module    | Declaration left out of the export                    |
|  [03]   | Package   | Module outside `exports`, imported through `#/<path>` |
|  [04]   | Workspace | `"private": true` manifest                            |
|  [05]   | Public    | Subpath in `exports`                                  |

Imports reach each scope through one specifier form:
- Files of one package import each other through `#/<path>`, named from package root
- Packages import other packages through public subpaths alone
- Public packages depend on public packages alone

| [INDEX] | [SMELL]                                      | [REBUILD]                                            |
| :-----: | :------------------------------------------- | :--------------------------------------------------- |
|  [01]   | `_name`, `internal/` folder, `@internal` tag | Mechanism of the narrowest scope reaching its reader |
|  [02]   | Relative import (`./`, `../`)                | `#/<path>`                                           |
|  [03]   | Package importing its own name               | `#/<path>`                                           |
|  [04]   | Relative path into another package           | That package's public subpath                        |

## [06]-[HOST_SUFFIXES]

Packages one host loads take no host suffix, and packages loaded by more than one host split host code by suffix:
- Shared modules compile under a program without host types, and `<concept>.<host>.ts` files under their host's program
- Suffixes are `node`, `browser`, `workerd` and `es5`, each finding its program without a line there, and export conditions of a host share its word
- `<concept>.worker.ts` is the entry of a Web Worker or worker thread, compiled with the module starting it
- Host-only capability takes its own subpath (`./<concept>.node`), beside `<concept>.ts` where a shared part exists
- One API implemented per host takes one subpath, its conditions (`workerd`, `browser`, `default`) mapping to `<concept>.<host>.ts` files

| [INDEX] | [SMELL]                                                       | [REBUILD]                                                         |
| :-----: | :------------------------------------------------------------ | :---------------------------------------------------------------- |
|  [01]   | Node built-in imported by a module other hosts load           | Host code moves to `<concept>.node.ts`                            |
|  [02]   | Suffixed files in a package one host loads                    | Suffix removed                                                    |
|  [03]   | Host-named files in a concept folder (`server/node.ts`)       | `server.node.ts`, `server.workerd.ts` under `./server` conditions |
|  [04]   | `.shared.ts`, `.common.ts`, or a host test (`typeof process`) | Unsuffixed module, host code under its suffix                     |
|  [05]   | One API exported per host at suffixed subpaths                | One unsuffixed subpath with host conditions                       |

## [07]-[FOLDERS]

Package roots hold the manifest, host manifests, `errors.ts`, the root concept, and the concept each root kinds folder implements:
- Root concept is the module domain folders import beside `errors.ts`, named like every module for its export (`shell.ts` exports `Shell`)
- Modules a host manifest names follow the shared folder rules in place of a host scaffold's folder per kind, as manifests accept any path
- Assets serving one module sit beside it, its stem opening the asset name (`reader.css`, `<executor>.schema.json`)
- Assets serving the whole package sit in one folder named for their kind (`styles/`), its aggregate named for the package

| [INDEX] | [SMELL]                                                           | [REBUILD]                                                       |
| :-----: | :---------------------------------------------------------------- | :-------------------------------------------------------------- |
|  [01]   | File beside a folder of one stem (`overlay.ts` beside `overlay/`) | Folder renamed to the plural of its kinds or its subsystem noun |
|  [02]   | `index.css` importing the package's stylesheets                   | Aggregate named for the package                                 |

## [08]-[NAMES]

Names derive from path and export, each fact sitting in one place, with identifier casing from `docs/Naming.md`:

| [INDEX] | [NAME]         | [FORM]                                                                                         |
| :-----: | :------------- | :--------------------------------------------------------------------------------------------- |
|  [01]   | Category       | Field term in kebab case, one across languages                                                 |
|  [02]   | Package folder | Concept word in kebab case, no category word                                                   |
|  [03]   | Package name   | `@<scope>/<folder>`, `@<scope>/<category>-<folder>` where other fields use the folder word too |
|  [04]   | Domain folder  | Field term in kebab case, plural for kinds of one concept                                      |
|  [05]   | Export         | Concept name, its folder or package word added where other packages name a concept so too      |
|  [06]   | Module file    | Primary export name in kebab case less that added word, host suffix before `.ts`               |
|  [07]   | Subpath        | Module path without extension (`./logs/system`, `./server.node`), no suffix under conditions     |
|  [08]   | Error          | `<Package>Error` exported from `errors.ts`                                                     |

Export and file follow one derivation: `icc/profile.ts` exports `IccProfile`, `queries/hit-test.ts` exports `HitTest`, and `viewer/vite.node.ts` exports `viewerVite`, as consumers import these names side by side with no alias.

| [INDEX] | [SMELL]                                                        | [REBUILD]                               |
| :-----: | :------------------------------------------------------------- | :-------------------------------------- |
|  [01]   | Folder and package name disagree (`lexer`, `@<scope>/parser`)  | One field term for both                 |
|  [02]   | Export other packages name alike, unqualified (`Manifest`)     | Export takes its folder or package word |
