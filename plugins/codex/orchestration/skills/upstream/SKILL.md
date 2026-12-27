---
name: upstream
description: "Use when mining upstream repositories for integration into a codebase, covering architecture, public APIs, focused tests, consumer adoption, and adversarial rebuilding"
argument-hint: "<repository-url> [<repository-url> ...]"
---

# [ORCHESTRATION_UPSTREAM]

Invoking this skill with URLs alone requests full integration in the current checkout, including focused tests before implementation. Infer destinations from local packages and callers. For a plan alone, deliver the source map and design in dependency order. Follow the user's scope for new products, commits and publication.

## [01]-[SOURCE_MAP]

Resolve each URL to its repository, commit and path. Share one complete local tree per revision. Treat linked files and folders as starting points. Record the destination revision and existing edits. List every folder and file under the local library, product, documentation and test roots.

Every participant lists the project guides, reads all guidance for the affected languages and loads the relevant language and host skills. Include architecture, functional design, interoperability, API, naming, file organization and quality. Resolve conflicting guidance against current declarations and apply the result to the work. When guide edits are in scope, correct the same gap across related guides and editions.

- Use `search:code` for repository sources, package releases and installed declarations
- Use `search:web` for current vendor documentation

Divide the reading by capability. Share one searchable map of paths, symbols and revision links across assignments.

1. List every upstream folder and file. Read every source file in full, including generators, bindings, tools, apps, examples and suites
2. Follow manifests, generated code and resources to the operations they enable. Trace optional paths and fallbacks to their actual conditions
3. Read each README, guide and recipe in full. Trace every promise to its implementation, uses and assertions. Mark discrepancies
4. Map local packages, imports, entries and exports. Read affected code and callers in full across products, bindings and languages
5. Map each upstream file and behavior to its local equivalent or gap, intended owner and consumers. Explain any exclusion

Combine overlapping sources by behavior. Keep distinct inputs, options, results and failures from each repository and preserve stronger local guarantees. Resolve conflicts against caller needs and the current SDK and dependency contracts.

## [02]-[SDK_DESIGN]

Design each package as an independently usable SDK. Write the shortest complete call through its public import for an outside client and an existing consumer. Trace both from construction through use, failure, cancellation and release. Keep product policy in the product.

| [INDEX] | [FOUND]                              | [REBUILD]                                                                           |
| :-----: | :----------------------------------- | :---------------------------------------------------------------------------------- |
|  [01]   | Existing owner with partial behavior | Complete the operation there and move every applicable caller to it                 |
|  [02]   | Shared operation tied to a product   | Move it to a library every consumer can import independently                        |
|  [03]   | Local copy of a native operation     | Use the provided operation and model the domain choices and failures it leaves open |
|  [04]   | Variants by caller                   | Model exclusive modes and independent options in one typed contract                 |
|  [05]   | Mixed concerns or fragmented files   | Split independent concepts and fold forwarding declarations into their owners       |

Read current vendor guides, installed SDK declarations and resolved package sources. Choose operations by availability, ownership, failure semantics and cost across the whole call. Preserve each request's choices and ordered results when sharing work. Account for cleanup after partial startup, early exit and standalone use.

Add a package when clients need an independent contract or dependency set. For an upstream app or command, extend an existing entry point when callers and lifetimes coincide. Choose a separate client of the same SDK when startup or dependencies need independent ownership.

Name folders, files and declarations in the field's terms. Plan exact paths to keep, create, move, merge or retire, manifest changes, import direction and the order in which callers adopt each operation.

## [03]-[BEHAVIOR]

Map upstream assertions to caller-visible guarantees and the local suites that exercise them. Preserve existing scenarios and add only cases that expose a distinct missed outcome. Where upstream provides a suite, keep additions within its case and file counts. Otherwise derive cases from documented behavior and real callers.

- Use `code:test` for independent expectations, fixture design and suite organization

Give one editor the affected suites before production edits. Exercise public operations through real package APIs and shared harnesses. Use isolated fixtures, peers or containers that own their resources and control time and inputs.

Divide all changed suites, moved cases, fixtures and their consumers among fresh adversaries for direct edits. Replace custom helpers with current package or harness operations where they preserve the behavior, timing and failures each case distinguishes.

As integration owner, run the focused cases against the original implementation before the corresponding production change. Use an existing entry point when it exposes the defect. Record the intended assertion failure separately from a missing API, build failure or skipped case. Carry the same assertions into the integrated run.

## [04]-[IMPLEMENTATION]

Give each independent change one writer and explicit paths. Start independent work together. Agree on shared signatures, invariants, lifetimes and failure semantics before dependent edits. The integration owner coordinates shared declarations, manifests and cross-package moves.

Use subagents for independent assignments and separate threads when requested. Brief each with the goal, source map, shared decisions and scope. Assign independent readers to architecture and reuse as edits arrive.

- Follow imports from outside each package to challenge entry points, dependencies, names and file boundaries
- Trace old and new callers to find repeated decisions, missed adoption sites and work the SDK can replace
- Use `code:rebuild` for changing declarations and consumers together
- Use `code:reduce` for eliminating duplicate logic and unnecessary public API

As each writer finishes, transfer the entire scope to a fresh adversary for direct edits while independent work continues. Each adversary reads the full Git diff against the starting revision, untracked files, complete implementations and unchanged callers. Use the newest applicable language features and SDK operations to reduce files, code, public declarations and external calls where the design preserves every capability.

| [INDEX] | [FOUND]                             | [REBUILD]                                                                 |
| :-----: | :---------------------------------- | :------------------------------------------------------------------------ |
|  [01]   | Repeated branching on the same mode | Derive behavior once on the type holding each mode's inputs               |
|  [02]   | Loops mutating intermediate state   | Compose native operations with expressions deriving each successive value |
|  [03]   | Effects mixed into domain decisions | Return pure decisions and perform effects at the resource owner           |

When requirements change, update the map and notify every affected owner. Reopen completed work that relies on a changed contract and keep independent work moving.

## [05]-[INTEGRATION]

Read the edited files alongside concurrent work. Resolve conflicts at the owning declaration. Carry changes through manifests, exports, registrations, bindings, resources, callers and examples. Remove superseded implementations and imports as their last readers move.

Give fresh agents independent readings of the combined revision. Divide each by capability and reuse the shared research.

- Trace every upstream file and recipe to the final public operation and real callers. Identify missing options and weaker outcomes
- Read every file in the affected packages. Trace ordering, partial failure, cancellation, release and the cost of external calls
- Read relevant vendor guides and SDK declarations in full. Find useful missing capabilities and native replacements for manual work

Read each finding at the affected declarations. Assign justified repairs to their owners, give the edits a fresh adversarial rebuild and update the map with the resulting public calls and consumers.

After the repairs, divide all changed folders among fresh editors. Apply the project's organization and naming guides to every changed file, including new files, products and suites. Put declarations in their proper sections and subsections. Replace invented names with terms from the field and carry renames through all references.

As integration owner, run all project commands yourself. Run diagnostics, builds and suites on the combined revision and required hosts. Collect all errors and warnings, fix their causes and rerun affected commands after edits. Confirm the original failing assertions now pass. Distinguish documented promises, implemented operations and observed results. Name remaining gaps and unexercised host paths before claiming coverage.
