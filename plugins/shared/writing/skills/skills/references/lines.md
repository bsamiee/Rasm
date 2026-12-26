# [LINES]

BEFORE is a line found in a skill, AFTER its rebuild, and WRONG a rebuild that looks right and fails, its defect in parentheses.

## [01]-[VAGUE]

- BEFORE: `Handle large inputs carefully`
- AFTER: ``Inputs past the reader's buffer size stream through `<reader>` in chunks, as a whole read exhausts memory``
- WRONG: `Large inputs need care to avoid memory problems` (still no condition, value, or action)

## [02]-[GARBLED]

- BEFORE: `Retries the server rejects are 429 and 503 apply backoff as for a timeout`
- AFTER: `Server rejections with 429 or 503 take the backoff a timeout takes`
- WRONG: `Rejected retries are 429. 503 applies as for a timeout` (split at the collision, second sentence still unreadable)

## [03]-[SPLIT]

- BEFORE: `` `std::bit_ceil(0U)` returns `1U`. Its input must have a ceiling representable in its type ``
- AFTER: `` `std::bit_ceil` returns `1U` for `0U` and is undefined for an input whose ceiling passes its type's range ``
- WRONG (one thought sheared into 2 items):
  - `` `std::bit_ceil(0U)` returns `1U` ``
  - `Inputs need a representable ceiling`

## [04]-[OVERLOADED]

- BEFORE: `On a cache hit return the item unless it expired, then fetch it, and fetch missing items too, but fail offline unless the item is fresh`
- AFTER:
  - `Fresh entry -> return the cached item`
  - `Missing or expired entry while online -> fetch the item`
  - `Missing or expired entry while offline -> report the failure`
- WRONG: `Return cached items and fetch missing ones` (expiry and offline behavior lost)

## [05]-[PROHIBITIVE]

- BEFORE: ``Avoid `-ffast-math` when testing for non-finite values or tracking rounding error. It permits finite-only math and reassociation``
- AFTER: ``Code testing non-finite values or tracking rounding error builds without `-ffast-math`, as the flag assumes finite math and reassociates``
- WRONG: ``Avoid `-ffast-math` for non-finite tests, it assumes finite math`` (ban kept, rounding case lost)

## [06]-[SEDIMENT]

- BEFORE: ``Runs write traces to `<out>/trace`, also when the run fails, but only with tracing on``
- AFTER: ``Runs with tracing on write traces to `<out>/trace`, failed runs included``
- WRONG: ``Runs write traces to `<out>/trace` (tracing on, failures included)`` (sediment moved into parentheses)

## [07]-[POINTERS]

- BEFORE: ``- Use the `debugging` skill of the program's language or host for its launch forms, attach routes, and runtime stack tools``
- AFTER: ``- Use `<language>:debugging` for launches and attaches in the program's language or host``
- WRONG: ``- See `<language>:debugging` [02]-[ROUTES] for attach routes`` (section name drifts)

## [08]-[COUPLING]

- BEFORE: `As the host loads the skill, run each volume read in parallel before writes change the available space`
- AFTER: `Measure available space on each affected volume before the first write`
- WRONG: `Run all reads in parallel before the first write` (keeps the schedule and loses what to measure)

## [09]-[CEREMONY]

- BEFORE: `Verify the build again before reporting. The compiler treats warnings as errors in this project`
- AFTER: `Project settings promote compiler warnings to errors` (kept with project build guidance)
- WRONG: `Always rerun the build` (workflow repeated, compiler setting lost)

## [10]-[SNAPSHOT]

- BEFORE: `` `Option.map`, `Option.flatMap`, and `Option.filter` keep absence ``
- AFTER: `Operations that transform only present values preserve absence`
- WRONG: `` `Option.map`, `Option.flatMap`, `Option.filter`, and `Option.zip` keep absence `` (list grew, principle still unstated)

## [11]-[ALLOWANCE]

- BEFORE: `Bodies use expressions over statements, though a loop is fine when it reads clearer`
- AFTER: `Use expressions for domain decisions. Fold a sequence by deriving each state from the previous state and the next item`
- WRONG: `Bodies use expressions, loops only where needed` (allowance kept, and agents widen it)

## [12]-[DESCRIPTIONS]

BEFORE, 38 words listing members:

```text
Use when the owner asks to refine guidance (a doc, skill, or memory) from code rebuilt against it, for a language, a principle, or a package, covering guidance sets, focus, files, base commits, concurrent rounds, outside edits, and results
```

- AFTER: `Use when revising guidance after implementation changes, covering ownership, applicability, and examples`
- WRONG: `Use when refining docs, skills, or memory for a language, principle, or package` (enumeration moved into situation)
