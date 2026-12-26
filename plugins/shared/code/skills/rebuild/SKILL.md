---
name: rebuild
description: "Use when implementing or restructuring code or configuration across declarations and consumers, covering ownership, public contracts, removal, and logic shape"
---

# [CODE_REBUILD]

Rebuild an operation from its purpose, public contract, and callers. Give each decision to the declaration that owns its inputs and carry the change through publication, bindings, and consumers. Apply the same principles to code, configuration, builds, and rules.

[REFERENCES]:
- [01]-[OWNERS](references/owners.md): Finding a capability in a dependency, generated interface, or host SDK

## [01]-[BASE]

Use the current brief and the work handed over, including uncommitted changes. On a fresh pass, use the diff to locate affected operations and reconsider their design against the source. Preserve concurrent work.

- Use the language, package, and host skills for the forms each target supports
- Use `code:reduce` for repeated decisions or work

## [02]-[READING]

Read the affected operation in full. Follow each changed declaration to the places that establish its meaning or depend on it.
- Inputs and outcomes: identify the accepted cases, refusals, defaults, effects, and failure behavior that callers and hosts rely on
- Consumers: combine symbol references with literal uses in manifests, bindings, registrations, and docs. Follow shared formats across languages
- Owners: for work done by hand, read the relevant declarations, including capabilities outside current imports
- History: consult the change that introduced an unexplained case when current code and callers leave its purpose unclear

## [03]-[EDITING]

Replace duplicated work at its owner and adapt every affected consumer in the same change. Remove supporting state, synchronization, and error handling only when their entire purpose disappears. Fix defects exposed by the change at their source.

| [INDEX] | [FOUND]                                                            | [REBUILD]                                                     |
| :-----: | :----------------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Lines trimmed around a hand-written decoder, parser, or codec      | Copy replaced with the owner's operation                     |
|  [02]   | Hand copy kept as faster or more convenient than its owner         | Owner called, a copy staying for a measured requirement       |
|  [03]   | Hand copy differs from the package on an accepted input             | Preserve the required behavior for that input                |
|  [04]   | Grammar, schema, protocol list, or enumeration beside its owner's   | Derive it from the owner                                     |
|  [05]   | Compiler or host rejects the new form                              | Resolve the violated constraint in the design                |
|  [06]   | Operation missing from a package's public contract                 | Implement the capability and expose it directly               |
|  [07]   | Another entry duplicating a variant of the same operation          | One operation that preserves the full range of choices        |
|  [08]   | Hook patching a host call the code itself made with short input    | Call made once with the full input its member takes           |
|  [09]   | Lock, shared reference, or text match tying a call to its own hook | Result read from the call, the state deleted                  |
|  [10]   | Private symbol or key bound where read (`@_silgen_name`, literal)  | One declaration in the module stating private host API        |
|  [11]   | Connection, watch, or handle duplicating a sibling's lifetime      | Share the owner's resource for that lifetime                  |
|  [12]   | Consumer working around a value its producer could state           | Producer states the value, the workaround deleted             |

## [04]-[OWNERS]

Use the declaration that supplies the required fact or behavior.

| [INDEX] | [OWNER]                          | [STATES]                                                           |
| :-----: | :------------------------------- | :----------------------------------------------------------------- |
|  [01]   | Language and compiler            | Synthesized equality, hashing, coding, initializers, pattern match |
|  [02]   | Standard library and runtime     | Collections, text, numbers, time, files, processes, JSON, URLs     |
|  [03]   | Platform SDK and host            | Names, paths, versions, events, dialogs, registries, behavior      |
|  [04]   | Package at its installed version | Parsers, codecs, protocols, schedules, layouts, diffs, globs       |
|  [05]   | Repository library               | Capability another library or product reads, extended in place     |
|  [06]   | Target declaration               | Fact no owner above states                                         |

Look for the capability in the package's public API and selectable features.

| [INDEX] | [FOUND]                                                   | [REBUILD]                                                               |
| :-----: | :-------------------------------------------------------- | :---------------------------------------------------------------------- |
|  [01]   | Feature, extra, or companion capability written by hand   | Feature, extra, or companion enabled in its owning manifest row         |
|  [02]   | Input class worked around beside a dependency handling it | Dependency's member or option for that class                            |
|  [03]   | Port of behavior available in the target language         | Native package providing the same contract                              |
|  [04]   | Weaker version of a capability a repository library holds | Repository library extended in general form, each copy's reader rebuilt |
|  [05]   | Private module reached by a hardcoded path                | Public API exposing the needed operation or type                        |

When an owner covers only part of the contract, compose its operation with the missing domain behavior.

Read host state and use host operations for behavior the host owns.

| [INDEX] | [FOUND]                                                          | [REBUILD]                                                    |
| :-----: | :--------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Code opening, saving, styling, laying out, or focusing by hand   | Host member performing it, code deleted                      |
|  [02]   | Name, path, size, version, key, or dialog kind as a literal      | Read from host state or declaration stating it               |
|  [03]   | List of applications per property (single instance, own dialogs) | Property read from installation or running process           |
|  [04]   | Version-keyed branch, path, or file kind                         | One path on newest release and betas                         |
|  [05]   | Panel, dialog, prompt, or theme drawn from primitives            | Host kind built by host members, diagnostics to logger       |
|  [06]   | Extra host instance opened to avoid managing document state      | Use the host's document and window APIs                      |
|  [07]   | Timer substitutes for a host event or dialog response            | Await the event or answer through the host                   |
|  [08]   | Row, output, or case deleted with its naming literal             | Derivation listing that row, or value moved to caller data   |
|  [09]   | Partial view of a host API                                       | Include augmentations and generated declarations in use      |

Host facts come from host-owned sources, in order:
- State: registries, receipts, databases, and property lists a host writes (`Info.plist`, LaunchServices, plug-in registries), read at run time
- Declarations: installed typings, scripting dictionaries, object models, and decompiled assemblies at the installed build
- Reference: the newest release's reference for a member installed declarations lack

Keep product decisions in the caller. Pass styles, paths, dimensions, and other choices into reusable operations as typed values. Where the host lacks an operation, compose its available capabilities with the domain rule.

## [05]-[REMOVING]

Remove a declaration when its replacement preserves the behavior and access its consumers need.

| [INDEX] | [KIND]                 | [GOES_WHEN]                                                     | [REPLACED_BY]                                |
| :-----: | :--------------------- | :-------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | Struct, record, class  | Repeats fields without adding a contract or behavior            | Owner's type or inference                    |
|  [02]   | Enum, union            | Repeats the same cases, fields, and invariants                  | Owner's type or inference                    |
|  [03]   | Alias                  | Renames a type, instantiation, or function type                 | Type at its use, or a declared record        |
|  [04]   | Constant, string row   | Restates an owner or merely renames a private single-use value  | Read from the owner or inline the value      |
|  [05]   | Bool pair, flag        | Selects among cases, or holds a fact the target derives         | One enum, derivation from target             |
|  [06]   | Wrapper, adapter       | Forwards a call unchanged, or converts as a package member does | Direct call, package's conversion            |
|  [07]   | Helper                 | Forwards inputs or repeats a decision its owner can make        | Direct call or decision at its owner         |
|  [08]   | Interface              | One implementation and no seam a caller fills                   | Concrete type                                |
|  [09]   | Parameter              | Private and passed alike or never, or target derives it         | Folded into owner, derivation                |
|  [10]   | Re-export              | Mirrors a module or crate, or forwards an unrelated dependency  | Direct import, selected items alone          |
|  [11]   | Error variant          | Repeats the same failure contract and behavior                  | Owner's error                                |
|  [12]   | Guard, fallback, retry | Duplicates a guarantee or hides a defect                       | Rely on the guarantee or fix the defect      |
|  [13]   | File                   | Splits one concept without a distinct role or language need     | Declaration with its owner                   |
|  [14]   | Generator              | Output equals input                                             | Source read directly                         |
|  [15]   | Dependency row         | No source, build, generator, runtime, or package uses it        | Remove at the scope of its last use          |
|  [16]   | CLI flag, subcommand   | Duplicates a derived value and offers no independent choice     | Derive it from the target or state           |

Criteria deciding a row:
- Public API: exports, capabilities a plan names, setting rows, suite exports, and host entry points stay without readers, in their owner's shape
- Tuples: group related values by name. Keep a declared type when it owns an invariant, operation, identity, or public contract
- Entry: remove unreachable cases only when the contract and construction exclude them. A missing local caller proves little about external inputs
- Refusal: delegate a guard to a callee when both reject the same inputs with the same errors, timing, and effects
- Recovery: preserve responses to external failures, progress bounds, and lifecycle policies. Fix the cause of retries that mask local defects
- Limits: preserve all accepted input across calls. Split work only when the results compose and the split preserves order and state

### [05.1]-[HAND_CODE]

Hand code performs a job a platform member, package, or tool performs:

| [INDEX] | [FOUND]                                                               | [REBUILD]                                                     |
| :-----: | :-------------------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Helper doing platform member's job (memo map, pair zip, sum, merge)   | Platform member (insert-or-compute, n-ary zip, sum, combiner) |
|  [02]   | Character loop doing text member's job (case map, quote-aware scan)   | Standard text member or one pattern                           |
|  [03]   | Encoded-to-domain conversion by hand (try, parse, then construct)     | Package codec stating both directions, construction by schema |
|  [04]   | Spawn of tool for values another owner resolved                       | Value read from its resolving owner, passed by caller         |
|  [05]   | Parse of tool's printed text where typed or structured output exists  | Typed API, structured output flag, or built-in module         |
|  [06]   | Text test on path, version, file name, or identifier (prefix, split)  | Relation member or glob of its type, shared by every site     |
|  [07]   | String joined into path, URL, key, or command line                    | Package builder (path join, URL, argument vector)             |
|  [08]   | Build-time file read and decoded at run time (manifest, bundled data) | Build-time import or embed the build tracks                   |
|  [09]   | Logic copied into each sibling project, exclusion hiding it           | Shared library extended in general form, each copy deleted    |
|  [10]   | State cells and lock kept consistent by hand                          | One record in one transactional or atomic cell                |

### [05.2]-[RESTATED_SHAPES]

Derive each form from the declaration owning its facts. Keep independent contracts and annotations that fix a boundary or preserve a type relation:

| [INDEX] | [FOUND]                                                                 | [REBUILD]                                               |
| :-----: | :---------------------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | Type repeating an inferred shape, or runtime value built to name a type | Inference or a named contract                           |
|  [02]   | Record copying fields out of value it can hold whole                    | Value held whole, readers deriving each field           |
|  [03]   | Tables keyed by one key held apart (allowed set, refusal map, labels)   | One table keyed once, row holding every fact of its key |
|  [04]   | Record per error or fault kind holding like fields                      | One error type with case per kind callers branch on     |
|  [05]   | Field serving no consumer, invariant, wire format, or round trip       | Decode only the required data                          |
|  [06]   | Annotation, description, or schema no host, model, or reader receives   | Deleted                                                 |
|  [07]   | Constant family sharing prefix (`MAX_`, `MIN_`, `DEFAULT_`)             | One value holding relation (`{ min, max }`)             |
|  [08]   | Literal per item in table (header per application)                      | Value derived where items are enumerated                |
|  [09]   | Guard repeated by every reader of wide shape                            | Shape narrowed once at construction                     |

### [05.3]-[INDIRECTION]

Members route a step through a copy, a parameter, or a second pass:

| [INDEX] | [FOUND]                                                                  | [REBUILD]                                                 |
| :-----: | :----------------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Copy of general member fixed to one argument (combinator per condition)  | General member taking argument, each copy deleted         |
|  [02]   | Repeated walks with compatible order, effects, and stopping conditions   | One traversal producing the required results              |
|  [03]   | Value fixed at construction converted or built again on each call        | Converted once where it is constructed                    |

### [05.4]-[CHECKER_FORCED]

Checker rules force forms that outlive their cause:

| [INDEX] | [FOUND]                                                                        | [REBUILD]                                             |
| :-----: | :----------------------------------------------------------------------------- | :---------------------------------------------------- |
|  [01]   | Discard, cast, or declaration inserted solely to quiet a rule                 | Fix the defect or the rule's false positive           |
|  [02]   | Fold hiding use from checker (names moved into loop)                           | Form checker reads, every use visible                 |

### [05.5]-[VALUES]

Values and messages lose the type or case they come from:

| [INDEX] | [FOUND]                                                                  | [REBUILD]                                                    |
| :-----: | :----------------------------------------------------------------------- | :----------------------------------------------------------- |
|  [01]   | Message joined around fragments, sentence spelled per case, site, or row | Complete message per case, derived once from typed fields    |
|  [02]   | Library failure naming no subject or reason                              | Failure naming what failed and why, remedy added by its tool |
|  [03]   | Failure caught as default (zero, empty, unknown kind), filtered later    | Expected failure alone caught as absence, others raised      |
|  [04]   | Global declared for value build tool or host supplies                    | Typed channel of that tool (import, generated module)        |

## [06]-[LOGIC]

Keep domain decisions pure and expression-oriented. Bind dependent steps and combine independent results. Preserve distinct algorithms, recovery decisions, and resource lifetimes.

Resolve compiler limits at the expression or type that triggers them. When a checker mistakes a flat chain for nested logic, correct the rule while retaining its coverage.

Judge nesting by decisions and lifetimes a reader must keep in mind together. Data literals, schema declarations, and builder chains add no decision by themselves. Follow the callbacks they contain. Combine traversals only when their order, effects, and stopping conditions agree.

Remove conversions the next step undoes and checks the type already guarantees. Chain dependent expressions with the same stopping rule. When callers repeat a decision the operation can make, rebuild its signature and callers together.

| [INDEX] | [FOUND]                                                               | [REBUILD]                                               |
| :-----: | :-------------------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | Packed expressions or a fold mutating an outer accumulator            | Simplify the decision and derive each state as a value  |
|  [02]   | Value lifted into a wrapper to skip a map                             | Plain value read in the map                             |
|  [03]   | Closure forwarding its arguments unchanged                            | Pass the operation directly                             |
|  [04]   | Type born of the pass naming an inner value                           | Value inferred at its reader                            |
|  [05]   | Caller locals routing around a callee's signature                     | Callee's signature rebuilt with every consumer          |
|  [06]   | Traversal swapped for one stopping sooner, presented as flattening    | Same items run, same failures raised                    |

Each shape replaces one repeated or nested form:

| [INDEX] | [SHAPE]                                   | [REPLACES]                                                                           |
| :-----: | :---------------------------------------- | :----------------------------------------------------------------------------------- |
|  [01]   | Match over a tuple of subjects            | Nested conditions over more than one discriminant                                    |
|  [02]   | Arm guard                                 | Inner condition one arm alone reads                                                  |
|  [03]   | Binding chain                             | Early returns, stacked unwrap guards, binds over a nested call                       |
|  [04]   | Release by the handle's protocol          | Bracket of acquire, use, and release callbacks                                       |
|  [05]   | Shared step hoisted                       | Same step repeated in every arm                                                      |
|  [06]   | Match in owner, miss as parameter         | Same match arms at every caller of an absent result                                  |
|  [07]   | Table or relation                         | Arms or rows differing by one value                                                  |
|  [08]   | Key type derived from record or host type | Union of keys a record or host type lists, written by hand                           |
|  [09]   | Iterator pipeline                         | Index loops, side collections, collect then filter or walk                           |
|  [10]   | Pipeline over a product, keyed lookup     | Loop inside a loop with a filter                                                     |
|  [11]   | One failure channel                       | Failure handler around each step                                                     |
|  [12]   | Accumulating collect                      | Loop with a mutable error list                                                       |
|  [13]   | Combinator choosing a value               | Decision inside a default-supplying closure                                          |
|  [14]   | Fold deriving each state from the last     | Loop carrying a value between steps                                                  |
|  [15]   | One parameterized member                  | Members differing by a value, flag, or case                                          |
|  [16]   | Tagged union, fields per case             | Kind field or flag beside optional fields, type per variant, flag read after a match |

Model the relationships the domain supports.
- Related quantities: state the relation once and expose the directions callers can solve from their available inputs
- Distinct states: keep a type or branch when it captures a real distinction, invariant, or operation
- Catalog: a standard set callers extend is the generated enumeration beside one validated custom case, never a hand list beside a constructor
- Named operations: retain independent algorithms, recursive definitions, resource scopes, and host callbacks regardless of caller count

Strings hold text a reader receives or a host's or wire's fixed token:
- Logic reading text shape, order, or spelling (a message pattern, a split index, a prefix test) -> the typed source or package predicate
- Closed set the code branches on -> the language's tagged union or enum, each case holding its behavior or data
- Host or wire string -> decoded once at its boundary into the host's type, consumers never seeing the string
- Code kept short by an erased error, an untyped read, a discarded message, a dropped case, or a loose decode -> its typed form

Reduce passes, allocations, and parsing while preserving accepted inputs, concurrency, and results.

## [07]-[CLOSING]

Each writer leaves the assigned behavior ready for integration. The owner of the combined change reconciles overlapping edits and handles project execution and delivery.

Common failures across consumers:

| [INDEX] | [KIND]            | [SIGN]                                                            | [REBUILD]                               |
| :-----: | :---------------- | :---------------------------------------------------------------- | :-------------------------------------- |
|  [01]   | Lost nesting      | Capture or restore at top level, nested levels overwritten        | Capture at every level written          |
|  [02]   | Nearest for exact | Lookup returning a neighbor's entry on a miss                     | Exact match tested, nothing on a miss   |
|  [03]   | Narrowed input    | Predicate, level, class, or grammar narrowed, rows lost           | Restore the full accepted input domain  |
|  [04]   | Changed identity  | Resource name, cache key, stored key, or label renamed            | Identity kept, or outside state moved   |
|  [05]   | Host compiler     | Newer language form in a file a host's own compiler builds        | Form host's compiler accepts            |
|  [06]   | Weakened check    | Lint lowered, rule narrowed, suppression, exclusion, extraction   | Finding fixed at its cause              |
|  [07]   | Hidden cause      | Lock, wait, retry, guard, hidden launch, kill, or flag over cause | Cause fixed at its owner                |
|  [08]   | Snapshot gate     | Check comparing output with a pre-change copy                     | Independent expectation, where specified |
|  [09]   | False safety      | Test that cannot reach its subject, guard over excluded state     | Fixture reaches its subject, guard cut  |
|  [10]   | Naive fix         | Fix another checker refuses, or one that fails to build           | Form every checker and compiler accepts |
|  [11]   | Stale read        | Edit made from a read taken before another write to the file      | File read again, edit made on it        |

Fix findings at their cause across affected projects. Carry independent expectations through the new public call. Change an expectation when its source changes and retire it when the behavior is retired.
