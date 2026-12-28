# [API]

Design public APIs around complete operations. Callers opening a device by identifier need discovery, capabilities, use and release. Use `docs/architecture/` for access levels, export lists and import paths in one language.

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

Judge each name by what a program outside this repository does with it:
- Publish what that program constructs, chooses, calls, matches, implements or receives
- Keep a public name with no reader here when that program would choose or call it
- Make a step of another operation private, and offer each choice the step had on the operation above it
- Add an operation where callers rebuild a library's work or combine its private steps. It belongs to the library owning its inputs, and the copies go
- Keep construction of an identifier the host issues private, and give callers a constructor for values they choose (a crop rectangle)

## [02]-[OPERATIONS]

### [02.1]-[INPUTS]

- Put an operation on the value holding the state it reads, changes or consumes. Functions sharing a first argument are missing members of its type
- Give one operation one entry, as names differing by one input are one name. Direction, format, size, pass and variant are its parameters or cases
- Keep the order of an operation's steps inside it. Callers state the result they want
- Give mutually exclusive modes separate cases, each holding the inputs its mode requires (every item, a given selection, a ranked query)
- Keep options composable when they hold in every mode (whether a row can be selected)
- Distinguish an omitted choice, an explicit empty selection and a request for the host default
- State a missing limit or choice as absence. C records use null, or a number outside the valid range, as 0 for a default hides a valid 0
- Carry units, coordinate spaces and identity in values crossing the call. Derive counts, offsets and formats from the data determining them
- Take the form callers hold (a duration over a deadline read from their clock), in the host's own type where it holds the value
- Resolve a default where its meaning is known. Pass the resolved choice through every step that uses it
- Give each value an input type allows a meaning. Derive displayed choices from the same cases, as a stored value outside them cannot be shown

### [02.2]-[RESULTS]

- Return absence for a successful lookup with no match. Keep a failed lookup distinguishable from an empty result
- Give each outcome the data valid in that state. A pending request has no output and a completed request owns its result
- Report a recoverable failure on its item when iteration can continue. End the sequence with a failure when the producer stops
- Preserve the original failure when cleanup can fail. Let callers distinguish a failed operation from a failed release
- Keep a returned type opaque when callers use it through a shared contract. Name the type when they construct it, match it or implement that contract

### [02.3]-[LIFETIMES]

Choose a lifetime where callers acquire the resource. Scoped calls hold it through suspension and finish its shutdown before returning, also when their body exits early or throws. Owners passed between operations need a call that ends their responsibility.

- Borrow storage for work completed within the call. Transfer ownership or copy the needed data for work that outlives it
- Keep state transitions under one owner. Take a coherent snapshot before suspension and apply a completion to the request that started it
- Share a session's scheduling, timeout and cancellation policy across operations that draw on the same resources
- Forward cancellation to the producer. Invoke callbacks outside locks, and stop them before releasing storage they can reach
- Publish a terminal state once and apart from buffered items, so a full queue dropping an item leaves the failure observable

## [03]-[DECLARATIONS]

Give each concept one declaration callers read at its import path, with its construction, choices and operations. Encode usage rules in signatures, types and attributes the compiler or host reads. Remove forwarding modules and signature copies once callers import the declaration directly.

- Give each type a public signature names a public path. Type the signature where inference reaches a dependency's private modules
- Publish the cases and properties callers match. Keep construction private when a factory enforces the invariants
- Publish native records callers fill. Keep foreign functions behind the operation that calls them
- Document the behavior a signature cannot state
- Declare a command with its arguments, defaults, help and failures where the host dispatches it
- Write output programs read apart from progress and diagnostics

Types owning a stored record declare its database schema:
- Declare tables, columns, keys and indexes there. Derive the deployed schema and row decoding from that declaration
- State renames and retirements there, as an absent name alone fits either
- Express rules the database can enforce as column types, keys and checks, which hold for every writer
- Publish a shared query as a view or macro with named parameters and result columns

## [04]-[PACKAGES]

Publish declarations and dependencies matching the implementation callers receive, for every supported runtime, subpath and feature selection.

- Describe a package by what someone can do after installing it
- Trace types in inputs, results, constraints, defaults and extension members to their declaring modules, and declare each dependency directly
- Give a shared record one owner that both the host and the device can depend on
- Publish compile dependencies for types in public signatures. Exclude runtime assets the host supplies
- Pack native libraries by runtime. Include the files a packaged build target reads and resolve them relative to the package
