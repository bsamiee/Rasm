---
name: reduce
description: "Use when eliminating repeated decisions, indirection, or work in code, covering focused refactors, owning declarations, consumers, and public contracts"
argument-hint: "<target> [<concern>]"
arguments: [target, concern]
---

# [CODE_REDUCE]

Remove repeated decisions, indirection, and work at their source. Keep useful capabilities reachable and supply missing operations callers need.

Model valid states directly. Decode foreign input once at the boundary. Keep domain logic pure and expression-oriented, bind dependent steps, and combine independent results.

[REFERENCES]:
- [01]-[TYPESCRIPT](references/typescript.md): Reducing TypeScript and JavaScript operations
- [02]-[RUST](references/rust.md): Reducing Rust declarations, derives, and traversals
- [03]-[CSHARP](references/csharp.md): Reducing C# code across generated members and host contracts
- [04]-[PYTHON](references/python.md): Reducing Python code across runtime and codec boundaries
- [05]-[SWIFT](references/swift.md): Reducing Swift code across synthesis, isolation, and access levels

## [01]-[TARGET]

Use `$target` or the scope named in the request as the starting point. Follow the affected operation through its declarations and consumers, including other projects and languages. Use `$concern` to focus on a particular cause such as repeated logic or redundant exports.

## [02]-[SKILLS]

Read the language guidance for the code being changed. Open package and host guidance when they own the operation. Use `code:test` for test design, `writing:names` for naming work, and `writing:prose` for prose rewrites. Resolve dependency behavior from the selected release and host facts from their declarations or live state.

## [03]-[CAUSE]

When callers rebuild the same value, look for a missing operation or an inadequate representation upstream. Change the owner and affected readers together. Remove obsolete paths as their last use goes.

## [04]-[SHARED_CONTRACTS]

Settle shared declarations with their consumers before dividing independent work. Keep a cross-language contract and its bindings together. The owner of the combined change reconciles overlapping edits and handles execution and delivery.

## [05]-[READ]

Read the affected operations and their callers in full. Trace domain facts to their declarations, host behavior to the host, and protocol requirements to their specification. Consult history when the current source leaves a decision unexplained.

For work performed by hand, look beyond current imports. Follow the relevant package guide, module index, and re-exports to candidate declarations at the release the target resolves. Compare their inputs, results, failures, and effects with the required behavior. Adopt dependencies through the owning manifest and catalog. Keep domain behavior the dependency leaves to its callers.

## [06]-[MAP]

Determine public visibility from the package contract and published entry points. Narrow implementation details to the files or modules that need them. Export lists and access modifiers alone can miss obligations imposed by runtime lookup or signatures.

Resolve symbols with language tooling. Follow generated members, bindings, dynamic registration, and literal uses in manifests and docs. Preserve public operations and choices even when no local caller uses them.

Find equivalent work by the behavior it implements. Similar names, clone reports, and matching fields suggest places to read. Compare both implementations and their callers before sharing a declaration.
- Shared rule with different inputs -> generalize the owner and move both callers onto it
- Different type relations, effects, evaluation order, or host contracts -> retain the distinctions in the model
- Caller repeating a lookup or conversion -> expose the operation directly while preserving the wider contract

Constraints divide by their source:
- External validator, store checker, host loader, or compiler error -> its rule read from its source or documentation, rebuilds kept inside rule
- Repository rule (lint, rule set, ast-grep rule, analyzer setting) flagging improved code -> rebuilt to flag real defects or deleted, in its own pass
- Published tool's own rule -> its documentation and source read before its configuration changes

## [07]-[CATEGORIES]

Categories describe causes and common forms. Reduce internals before moving or publishing them when those changes depend on the reduction. Rebuilds come from the declarations, constraints, and readers that give each operation meaning.

### [07.1]-[REDUNDANT_CODE]

Trace what each declaration supplies to its consumers.
- Declaration repeating another's fields and contract -> readers rebuilt on the original
- Annotation, schema, or description -> remove only when it serves no public, tooling, runtime, or generated contract
- Decoded fields -> retain data required for validation and round trips, even when local code reads only a subset
- Guard or re-parse over state its type excludes -> removed, guards each reader of wide input repeats becoming one validation at construction
- Read before call with host side effect (create, refresh, notify) -> kept, as it guards host writes
- Fallback, catch, or retry hiding its cause -> cause fixed at its source, recovery hosts or protocols require (timeout, compensation) kept
- Error variant restating source error -> source error passed through
- Generated members -> trace their callers, conformances, and public obligations before removing the attribute, macro, or derive

### [07.2]-[TYPES]

Use product types for independent facts, sum types for exclusive states, and parameters for variations of one operation.
- Alias or interface forwarding an existing shape -> infer it or refer to its source at the reader
- Names stating the same fact (`X` beside `Xs`, `x`, `makeX`, `XOf`) -> one owner, with derived forms where readers need them
- Distinct type and value roles, or declarations required by a host or API -> kept without copying fields
- Struct or interface per variant, or booleans encoding exclusive modes -> one tagged union over valid states, each case's data as its fields
- Optional fields set together -> one optional record
- Hand-written type restating value, builder, host, or package declaration -> type derived from its source, boundary decode where none exists
- Types of one concept in more than one form -> one type, narrower forms derived at their reader
- Wrapper type holding no rule, string type standing for closed set -> its value type, union of set
- Readers narrowing wide shapes each time -> shape narrowed at construction
- Interface forwarding one implementation with no contract of its own -> use the concrete type, inherent members, or functions
- Interface serving substitution, client implementations, generic constraints, or a shared extension -> keep its contract
- Nominal or stated type holding identity, invariant, public contract, or correlation inference loses -> kept

### [07.3]-[PASS_THROUGH]

Indirection adds no fact, and its body or value belongs at its caller:
- Helper forwarding arguments -> callers use the operation directly. Keep a named algorithm, resource scope or recovery decision even with one caller
- Helper restating host, package, or tree member -> duplicated-logic finding, never inlined first
- Wrapper calling one member unchanged -> direct call to the member
- Local read once restating value or name -> value at its reader
- Parameter the callee derives, or every caller passes alike with no public contract varying it -> value derived or folded inside it
- Function the language or host requires by name (recursion, a host-called signature) -> kept as a member of its owner

### [07.4]-[DUPLICATED_LOGIC]

Share the operation where its inputs and contract are known.
- Parser, codec, retry, formatter, or host operation (process, path, dialog) written by hand -> package or host member doing the job
- Copy or weaker version of logic in the tree -> owning module's member extended to its general form, each copy's readers rebuilt on it
- Adapters of one contract shaped apart (field in one, per-call value in another, module constant in third) -> one shape the contract states
- Members differing by value, flag, or case -> one member taking it, distinct operations kept apart
- Member compilers or generators write -> attribute, derive, or record form with identical serialization
- Repeated walks -> combine compatible traversals, preserving evaluation order, early exits, and carried state
- Parallel tables sharing one key -> group the facts by key. Keep explicit values distinct from missing keys when the lookup treats them differently

### [07.5]-[LITERALS]

Derive facts from the declaration or input that defines them.
- Constant read once, renaming its value alone -> value inline at its reader
- Constants one relation joins (minimum and maximum) -> one value stating the relation
- Literal stated by host, package, or manifest -> read from its declaration
- Literal per item (header per application) -> derived at the earliest point listing its items, every downstream literal deleted
- String compared to choose behavior -> logic over the value it names, closed sets of cases carrying behavior becoming tagged unions or enums
- String joined into path, URL, or command, or number with unit -> builder or value of its module
- Parse of human-formatted output -> typed API or structured output
- Wire or host spelling -> decoded once at its boundary into host or domain type, spelled exact there alone
- Product fact inside library (rule table, name, path) -> product passing it as caller data, library taking its general form
- Constant shared by readers with no source stating it, or value compiled once at module scope (pattern, schema, formatter) -> kept

### [07.6]-[NESTING]

Trace decisions through branches, callbacks, and loops. Remove redundant conversions and use the operation that already expresses the step. Chain dependent expressions that stop for the same reason. Match values already available together and keep conditional work in its arm.

Preserve laziness, cancellation, failures, and resource lifetimes. A fold derives the next state from its inputs. A callback mutating an outer accumulator leaves the original loop in place.

### [07.7]-[EXPORTS]

Exports give callers rich, direct operations. Combine repeated work and keep the distinct choices available to callers.
- Forwarding with no change to visibility, stability or caller ergonomics -> readers on the declaring module
- Implementation detail -> narrowest visibility that includes its readers
- Operations on one receiver -> methods where the language supports them. Group independent operations in their owning module
- Export restating another source -> expose that source when callers retain the same information and access
- Readers re-deriving unexported type -> type exported once, each re-derivation deleted
- Repeated exports for one capability -> export its owner, sharing a name when callers need both type and value
- Export letting readers change module state -> module-private, readers on its operations
- Dependency after its last source, generator, build, packaging, or runtime use -> remove its entry and any unused catalog entry

### [07.8]-[NAMES]

Names state what things are in their field's words, one name per concept, and names hosts, wire formats, or tools resolve stay exact:
- Joined word naming job other than its pair's (`runHook` beside `Hook`, running effects and no hook) -> name of its own job
- Word no field documentation uses -> field term, renamed through language tooling in every reference, file, folder, and doc
- Name restating its module or mechanism -> noun for value, verb for function
- Folder or file named by mechanism -> named by concept
- File or folder repeating its parent's word (`mod/mod.ts`) -> parent's word dropped

### [07.9]-[STRUCTURE]

Group related declarations by the concept they express. Keep language, host, and publication boundaries that give a file a distinct role.
- Public entry exposing internal setup -> keep setup inside the package and expose the operation directly
- Entry mirroring another module -> publish the declaring module when it serves the same callers
- Declaration reached through an unrelated concept -> move it to its owner and update all readers
- Move creating an import cycle -> put the shared dependency upstream of both sides or change which side owns the operation
