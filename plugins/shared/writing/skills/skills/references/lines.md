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

BEFORE, one sentence holding every case:

```text
Targets naming a cloud drive send your next call to Read `references/<cloud>.md`, and targets naming a remote machine, a container engine, or a cache store to Read `references/<machines>.md` before any `ssh` call, its steps replacing [STEPS]; Read each again after a compaction.
```

- AFTER (one case per item):
  - ``Cloud drive target -> read `references/<cloud>.md` before the first call``
  - ``Remote machine, container engine, or cache store target -> read `references/<machines>.md` before any `ssh` call``
  - ``Machine target -> steps of `references/<machines>.md` replace [STEPS]``
  - `Compaction -> each loaded reference read again`
- WRONG: same sentence cut at its semicolon into 2 items (conditions still chained, tool name `Read` still leading)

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

- BEFORE: `Volume reads run as Claude Code loads this skill, and a Read of this file sends each line as its own parallel call first`
- AFTER: `Run each command below as its own parallel call before the first measurement` (harness and tool names became an action any host takes)
- WRONG: `Run each command below in parallel, as Claude Code allows, before the first measurement` (host name kept as a reason)

## [09]-[CEREMONY]

- BEFORE: `6. Verify: rerun the build and confirm zero warnings before reporting`
- AFTER: `` 3. Build: `<tool> build`, which exits non-zero on any warning under project settings `` (tool fact moved to the step running it)
- WRONG: (step deleted whole) (warnings failing the build went with it)

## [10]-[SNAPSHOT]

- BEFORE: `` `Option.map`, `Option.flatMap`, and `Option.filter` keep absence ``
- AFTER: `Option combinators carry absence through every step`
- WRONG: `` `Option.map`, `Option.flatMap`, `Option.filter`, and `Option.zip` keep absence `` (list grew, principle still unstated)

## [11]-[ALLOWANCE]

- BEFORE: `Bodies use expressions over statements, though a loop is fine when it reads clearer`
- AFTER: `Bodies are expressions, collections passing through folds and pipelines`
- WRONG: `Bodies use expressions, loops only where needed` (allowance kept, and agents widen it)

## [12]-[DESCRIPTIONS]

BEFORE, 38 words listing members:

```text
Use when the owner asks to refine guidance (a doc, skill, or memory) from code rebuilt against it, for a language, a principle, or a package, covering guidance sets, focus, files, base commits, concurrent rounds, outside edits, and results
```

- AFTER: `Use when refining guidance against code rebuilt to it, covering rounds, focus, and results`
- WRONG: `Use when refining docs, skills, or memory for a language, principle, or package` (enumeration moved into situation)
