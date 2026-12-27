---
name: upstream
description: "Use when integrating supplied upstream repositories into a codebase, covering source mapping, overlapping capabilities, focused tests, and consumer adoption"
argument-hint: "<repository-url> [<repository-url> ...]"
---

# [ORCHESTRATION_UPSTREAM]

Invoking this skill with repository URLs alone requests full integration in the current checkout, including focused tests before implementation. Infer destinations from local packages and callers. In a project brief, only repositories selected for adoption are integration targets. Use examples and comparisons only for research.

For a plan alone, deliver the source map and design in dependency order. Follow the user's scope for new products, commits, and publication.

- Use `orchestration:project` for the shared workflow from research through integration

## [01]-[SOURCE_MAP]

Resolve each integration URL to its repository, commit, and path. Share one complete local tree per revision. Treat linked files and folders as starting points. List every folder and file under the local library, product, documentation, and test roots.

Divide the reading by capability. Record upstream sources and local uses in the shared project map with paths, symbols, and revision links.

1. List every upstream folder and file. Read every source in full, including generators, bindings, tools, apps, examples, and suites
2. Follow manifests, generated code, and resources to the operations they enable. Trace optional paths and fallbacks to their actual conditions
3. Read each README, guide, and recipe in full. Trace every promise to its implementation, uses, and assertions. Mark discrepancies
4. Trace local packages, imports, entry points, and exports to their callers across products, bindings, and languages
5. Map each upstream file and behavior to its local equivalent or gap, intended owner, and consumers. Explain any exclusion

Combine overlapping sources by behavior. Keep distinct inputs, options, results, and failures from each repository and preserve stronger local guarantees. Resolve conflicts against caller needs and current SDK and dependency contracts.

For an upstream app or command, extend an existing entry point when callers and lifetimes coincide. Choose a separate client of the same SDK when startup or dependencies need independent ownership.

## [02]-[ADOPTION]

Map upstream assertions to caller-visible guarantees and the local suites that exercise them. Preserve existing scenarios and add only cases that expose a distinct missed outcome. Where upstream provides a suite, keep additions within its case and file counts. Otherwise derive cases from documented behavior and real callers.

Include all upstream trees in the independent readings of the integrated revision. Trace every upstream file and recipe to the final public API and its actual callers. Rebuild the owning declarations and their consumers wherever options are missing or outcomes are weaker.
