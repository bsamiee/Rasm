# [API]

Design public APIs around complete operations. Callers opening a device by identifier need discovery, capabilities, use and release.

## [01]-[CALLERS]

Start from the product, module or subpath callers import. Follow each input back to its source and each result forward to the decisions callers make with it.

| [INDEX] | [CALLER_NEEDS]    | [EXPOSE]                                        | [KEEP_PRIVATE]                      |
| :-----: | :---------------- | :---------------------------------------------- | :---------------------------------- |
|  [01]   | Choose a resource | Discovery, identity and capabilities            | Registry, cache and platform lookup |
|  [02]   | Create a value    | Initializer or factory accepting valid inputs   | Storage and derived fields          |
|  [03]   | Select behavior   | Policy, independent options and units           | Branches that implement each choice |
|  [04]   | Use a result      | Operations, projections and cases               | Intermediate representations        |
|  [05]   | Recover           | Distinct failures and the data each carries     | Translation of host errors          |
|  [06]   | Finish work       | Completion, cancellation and ownership transfer | Locks, callbacks and release order  |

Read the operations sibling modules and applications perform with privileged access. When they combine private steps to do work an outside caller needs, give the owning library that operation and keep its steps private. Preserve capabilities even when no local caller uses them.

Keep construction of a host-issued identifier private when callers obtain it through discovery. Give them a constructor for values they choose (a crop rectangle).

## [02]-[OPERATIONS]

### [02.1]-[INPUTS]

- Put an operation on the value holding the state it reads, changes or consumes. Name the call for the result or effect callers observe
- Give mutually exclusive modes separate cases, each holding the inputs its mode requires
- Keep independent options composable. Distinguish an omitted choice, an explicit empty selection and a request for the host default
- Carry units, coordinate spaces and identity in values crossing the call. Derive counts, offsets and formats from the data determining them
- Take the form callers hold (a duration over a deadline read from their clock). State a missing limit as absence and give zero its own meaning
- Resolve a default where its meaning is known. Pass the resolved choice through every step that uses it
- Give each value an input type allows a meaning. Derive displayed choices from the same cases, as a stored value outside them cannot be shown

For a list, showing all items, showing a supplied selection and ranking by a query are competing modes. Whether a row can be selected is independent of the mode. Filtering and ranking change positions while each row keeps its original identity.

### [02.2]-[RESULTS]

- Return absence for a successful lookup with no match. Keep a failed lookup distinguishable from an empty result
- Give each outcome the data valid in that state. A pending request has no output and a completed request owns its result
- Report a recoverable failure on its item when iteration can continue. End the sequence with a failure when the producer stops
- Preserve the original failure when cleanup can fail. Let callers distinguish a failed operation from a failed release
- Keep a returned type opaque when callers use it through a shared contract. Name the type when they construct it, match it or implement that contract

### [02.3]-[LIFETIMES]

Choose a lifetime where callers acquire the resource. Scoped calls hold it through suspension and await shutdown before returning. Owners passed between operations need a call that ends their responsibility.

```swift
try await device.withCapture(format: format) { frames in
    for try await frame in frames {
        try await sink.write(frame)
    }
}
```

Let `withCapture` own shutdown when the loop exits early or the sink throws. Forward cancellation to the producer, and stop delivery before releasing storage callbacks can reach.

- Borrow storage for work completed within the call. Transfer ownership or copy the needed data for work that outlives it
- Keep state transitions under one owner. Take a coherent snapshot before suspension and apply a completion to the request that started it
- Share a session's scheduling, timeout and cancellation policy across operations that draw on the same resources
- Store terminal failure separately from buffered items. Dropping an item from a full queue must leave the failure observable
- Publish the terminal state once. Resume waiters and invoke callbacks outside the critical section

## [03]-[DECLARATIONS]

Give each concept a declaration callers read at its import path, keeping construction, choices and operations together. Encode usage rules in signatures, types and attributes the compiler or host reads. Remove forwarding modules and signature copies once callers import the declaration directly.

### [03.1]-[SWIFT]

- Expose the library product and declare each target's direct dependencies. Use `public import` for dependencies named in public signatures
- Expose the required initializers, factories and associated types. Synthesized memberwise initializers are at most internal
- Reserve `package` for cooperation within a package. Use `open` when callers supply subclasses or override behavior
- Read calls with their argument labels. Distinguish a mutating operation from one that returns a new value
- Use `throws(Failure)` for a known failure type. Preserve it through closures, asynchronous operations and iteration
- Carry isolation through requirements and callbacks. Use `Sendable` for safe sharing and `sending` to transfer a disconnected value
- Use `~Copyable` for a unique owner. Tie a borrowed `~Escapable` view to its source's lifetime

Read calls from outside the package. An internal member can leave its spelling reachable through dynamic member lookup, which returns the raw host value. Expose the member that applies library semantics.

Combine independent flags with set operations. Keep `none` as a case when it names a distinct state. Write its type (`Overlay.none`) where readers can mistake `.none` for `Optional.none`.

### [03.2]-[CLANG_IMPORTS]

A Clang module map groups headers for import. Choose an umbrella only when every header it discovers belongs in the module, including headers the installer adds. List individual headers when the public set is narrower. An include, a link dependency and a Swift import each have their own declaration.

Put ownership, bounds, nullability and enum semantics on the declaration. Read the Swift interface the importer derives. Use `swift_name` to place an operation on its receiver when all readers accept the attribute. For a shared or external header, put the refinement in `<Module>.apinotes` beside the map. Frameworks carry public notes in `Headers`.

```yaml
Name: Geometry
Functions:
    - { Name: pixel_extent_scaled, SwiftName: 'pixel_extent.scaled(self:by:)' }
```

For `pixel_extent_scaled(pixel_extent, double)`, `self:` places the operation on the first argument. Swift calls `extent.scaled(by: factor)`. The linker still resolves `pixel_extent_scaled`.

- Spell each `Name` as the header does, as notes matching no declaration pass silently. Put `Fields` under their named tag
- Read the imported cases before listing any `Enumerators`. A common prefix can disappear on import. A field keeps its declared spelling in the memberwise initializer and at every use
- Give unrelated handles distinct incomplete struct tags. For a manually managed reference imported as a class, make unsafe use explicit and keep the release operation with the owner
- Close an enum when the producer guarantees its complete set of cases. Preserve unknown values from an extensible producer
- Select an overloaded C++ declaration by its parameter types in `Where.Parameters`
- Distribute headers, module maps and required notes together. Leave out refinements the importer derives

### [03.3]-[NATIVE_CALLS]

- Match an imported declaration with `@implementation`. Use `@c` for C and `@objc` for Objective-C
- Keep `@_cdecl` for Core Foundation signatures on compilers that reject those types under `@c`
- Write result slots with `initialize(to:)`, as assignment first releases the reference a slot held
- Count elements with `__counted_by` and bytes with `__sized_by`. Mark a borrow nonescaping when the callee finishes with it before returning
- Accept a null address for an empty buffer, as empty `Span` values can have no base address
- Define what each status writes. Callers receiving a new retained value per copy release each copy and close the request once
- Preserve bounds and ownership on the callable declaration. Indirect calls through function pointers can lose importer refinements
- Match linkage, calling convention and symbol visibility at the exported function. Resolve an optional symbol with its declared function type
- Bind each resource at the index and address space its shader declares. Keep its storage alive until the command completes

Give shader authors access to the buffer layout. Let callers drawing a path supply geometry and paint. Construct the record inside the drawing operation, binding each resource and writing its handle from the same input.

Match field offsets, scalar widths, alignment and array stride across host and device. Padding a buffer's length leaves misplaced fields at the wrong offsets. Distinguish packed and aligned vectors in the field types even when both hold the same number of components.

### [03.4]-[C_SHARP]

- Give a public case a public type and readable properties when callers match it. Keep construction internal when a factory enforces its invariants
- Name a repeated tuple when it represents one value with its own operations. Preserve tuple element names a host uses to bind an override
- Expose native records that callers fill directly. Keep native functions used to implement managed operations internal
- Give a flags enum a named zero value, `None`. In Swift, the same bits form an empty option set, written `[]`

### [03.5]-[RUST]

- Give each public item a path through a public module or a selected `pub use`. Parents can own the name and hide the implementing module
- Gate the item, its public path and its dependencies together. Include trait bounds, associated types and errors in that decision
- Resolve an exported declarative macro's own helpers through `$crate`. Read caller metadata at the expansion site

### [03.6]-[TYPESCRIPT]

- State an operation's input as its own type. Reading it out of a generic service can leave that service's type parameters in the declaration
- Name the public type at the declaration when inference reaches into a dependency's private modules
- Share a schema wherever the protocol carries the same value. Distinguish missing fields, explicit nulls and failed operations

### [03.7]-[PYTHON]

- List public names in the defining module's `__all__`. Include each type outside callers construct, match, implement or receive
- Include inline annotations with `py.typed` or distribute matching stubs. Put behavior signatures cannot convey in public docstrings
- Pass a callable for an optional integration. Hosts relocating packages can rewrite imports and miss module names in strings

### [03.8]-[SQL]

- Declare tables, columns, keys and indexes in the type that owns the record. Derive the deployed schema and row decoding from it
- Reconcile a live database to that declaration. State renames and retirements there, as an absent name alone fits either
- Express rules the database can enforce as column types, keys and checks, which hold for every writer
- Publish a shared query as a view or macro with named parameters and result columns

### [03.9]-[HOSTS]

Declare commands, arguments, defaults, help and failure modes where the host dispatches them. Derive available choices from the same values execution accepts. Keep output programs read separate from progress and diagnostics.

## [04]-[PACKAGES]

Trace types in inputs, results, constraints, defaults and extension members to their declaring modules, and declare each dependency directly. For every supported runtime and feature selection, publish declarations and dependencies matching the implementation callers receive.

- Install each public header with the headers it includes. Keep device entry points and implementation headers in their own targets
- Give a shared record one owner that both the host and the device can depend on
- Publish compile dependencies for types in public signatures. Exclude runtime assets the host supplies
- Pack native libraries by runtime. Include the files a packaged build target reads and resolve them relative to the package
- Match types and code for each `exports` subpath and runtime condition. Declare dependencies callers need solely for types
