---
name: project
description: "Use when creating, deepening, or rebuilding a project by path or capability, covering research, SDK design, architecture, parallel implementation, and adversarial rebuilds"
---

# [ORCHESTRATION_PROJECT]

Start from a project name, path, or capability. Infer languages, hosts, and callers from the workspace. Carry the work through integration. For research or planning alone, stop at the source map, proposed calls, and file plan.

- New project -> work back from the user's task to the operations a client needs
- Existing project -> deepen workflows where callers lose choices, repeat work, need private access, or cannot finish
- Rebuild -> reconsider each operation's owner and entry point

Separate projects to change, callers to migrate, and sources to study. Use examples for design ideas. For upstreams selected for adoption, read the complete tree and map each file and documented promise to its implementation, local owner, and consumers. Change tests only when the request includes them.

## [01]-[RESEARCH]

Record starting revisions and local edits. For cited threads, read user requests and corrections in order, distinguish agent proposals, and trace decisions into source.

Every participant lists the documentation, loads the language and host skills, and reads all guides for the affected languages. Include architecture, functional design, interoperability, API, file organization, naming, and quality. Resolve conflicts against current declarations. Update related guides and editions together when requested. Share revisions with active agents.

Divide research by capability among parallel subagents. Share one searchable map of paths, symbols, and decisions. For a new project, start with the intended callers and the closest existing packages.

- List every folder and file in the target and the libraries for each affected language. Map entries, exports, and dependencies
- Read every target source and affected caller in full. Trace imports, bindings, registrations, and shared formats across languages
- Follow uses in products, examples, benchmarks, and suites. Find independent implementations of the same behavior
- Compare strong libraries across languages and sibling repositories. Trace demanding workflows to the APIs that enable them
- Compare manifests, resolved package sources, and enabled features with the newest releases and prereleases
- Read current vendor guides and installed SDK declarations beyond the operations already in use
- For gaps, search public repositories by task, SDK symbol, and dependency. Read implementations and products using them
- Use `search:code` for dependencies, SDKs, and public repositories
- Use `search:web` for official guides and discovery

Link findings to declarations and calls at their revisions. Distinguish files listed, sources read, documented promises, and observed behavior. Explain which designs transfer and what callers gain. Give fresh agents the sources and studies to correct the map before dependent work.

## [02]-[DESIGN]

Write the shortest complete call through a public import or host action. Pair it with a demanding workflow from a real consumer. Where none exists, label the workflow as proposed. Vary an input that changes the result. Follow each result into the next operation, including recovery from partial failure.

Map each capability or gap to its public call, owning declaration, SDK operation, and consumers. Decide what to reuse, extend, replace, or build by comparing caller effort, dependencies, and external calls from construction through release. Preserve local operations, options, and outcomes even without callers.

Design each library as an independent SDK. Extend partial operations at their owner. Add packages for capabilities or dependencies clients choose independently. Products own content and policy. Add products only on request.

| [INDEX] | [FOUND]                                          | [REBUILD]                                                            |
| :-----: | :----------------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | Packages rely on each other's private state      | Merge around the capability clients install together                 |
|  [02]   | Basic use requires an optional integration       | Isolate its API, errors, and dependencies in a feature or target     |
|  [03]   | Callers combine SDK calls into reusable behavior | Expose the operation in the library owning its inputs                |
|  [04]   | Caller choice disappears                         | Derive it from the state that determines it or accept a typed input  |
|  [05]   | Variants repeat one operation                    | Give exclusive modes typed cases and combine independent options     |
|  [06]   | Callers rebuild state between operations         | Preserve identity, ownership, and partial results in public types    |
|  [07]   | Barrel or forwarding chain                       | Point the public entry directly at the defining module               |
|  [08]   | Scattered declarations or unrelated subjects     | Group concepts with their operations and split independent contracts |

Draw the proposed tree in the field's terms. Keep packages flat until modules share a narrower subject. For each file, name its responsibility and whether to keep, add, move, merge, rebuild, or retire it.

Plan edits in dependency order from manifests and signatures through exports or registrations to callers. Name imports and calls to replace, how choices reach the SDK, and who cleans up after partial startup, early exit, or cancellation.

## [03]-[IMPLEMENTATION]

One owner integrates and runs all project commands. Give each assignment an observable outcome and each file and contract one active editor. Use subagents for bounded work. When the user asks for separate threads, give each a continuing responsibility, the shared map, and a route back to the integration owner.

Brief writers on goal, context, and scope with the revision, required reading, studies, callers, and owned paths. Agree on shared signatures, invariants, lifetimes, and failures before dependent edits.

For requested tests, assign one writer before production edits. Mine local and upstream suites for the smallest cases exposing distinct, consequential failures through the public API. Use real packages and shared harnesses. Fixtures, peers, or containers own resources and control inputs and time.

For requested test work, the owner runs each case through the original entry before the repair. For new operations, start with the first callable revision. Record the intended assertion failing and passing unchanged after repair. Missing APIs, setup failures, and skips leave behavior unexercised.

- Use `code:test` for case selection and independent expectations
- Use `<language>:testing` for fixtures and suite design

Start independent changes in parallel. Use the newest applicable language and SDK features. Derive domain decisions with pure expressions over typed values. Migrate bindings, callers, examples, benchmarks, and guidance with the public entry.

- Use `code:rebuild` for declarations and their consumers

Assign independent readers to follow edits and send findings to writers. When contracts or requirements change, update the map, notify editors, and reopen affected work.

- Structure -> list the evolving tree and challenge package entries, dependencies, file boundaries, and domain names
- Reuse -> trace repeated work to its library or SDK owner and find callers that benefit from the new operations

## [04]-[ADVERSARIES]

As each writer finishes, transfer the entire assignment and brief to a fresh adversary for direct edits while other work proceeds. Include changed suites, moved cases, fixtures, and their consumers. Each adversary reads the full Git diff from the starting revision, untracked files, complete implementations, and unchanged callers.

| [INDEX] | [FOUND]                                  | [REBUILD]                                                         |
| :-----: | :--------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | Shared work uses one caller's options    | Share common steps and apply each request's choices separately    |
|  [02]   | Partial results lose identity or cause   | Preserve each input's position, outcome, and recovery information |
|  [03]   | Branches repeat a decision               | Derive behavior once on the type holding the inputs               |
|  [04]   | Local code recreates an SDK operation    | Use the current API directly and keep the domain logic            |
|  [05]   | Loops mutate intermediate state          | Compose native operations deriving each successive value          |
|  [06]   | Effects mix with domain decisions        | Return pure decisions and act at the resource owner               |
|  [07]   | Tests reproduce an implementation defect | Derive expectations from the public contract                      |
|  [08]   | Fixtures duplicate package behavior      | Use the package or harness with the same timing and failures      |

- Use `code:reduce` to cut files, lines, declarations, exports, and runtime work while preserving capabilities

## [05]-[INTEGRATION]

Read the edited files and callers yourself alongside concurrent work. Resolve conflicts at the owning declaration. Reconcile manifests, exports, registrations, bindings, resources, and lifetimes across projects. Remove superseded paths with their last uses.

Divide the combined revision by workflow among fresh agents using the shared map.

- Trace each capability through its public call to all consumers, including unchanged ones. Follow each option to its effect
- Read every file in affected packages for ordering, partial failure, cancellation, release, and external call costs
- Read relevant vendor guides and SDK declarations in full for missed capabilities and native replacements
- Revisit the strongest studies and seek new implementations for gaps the combined workflows reveal

Read findings against the cited code. Give the owners concrete repairs and missing capabilities that serve the agreed workflows. Assign fresh adversaries to their edits.

Divide changed folders among fresh editors. Apply organization and naming guides to every changed file, including new files, products, and suites. Arrange sections and subsections and apply domain names across references.

Run diagnostics, builds, and suites on the combined revision and required hosts. Collect all warnings and errors in scope, fix their causes, and rerun affected commands after edits. Exercise both workflows through real entries. Update the map with implemented calls, actual consumers, observed outcomes, and gaps. Name unexercised paths and what blocked each.
