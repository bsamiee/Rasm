# Functional programming in Rust

Write a function as the expression for its answer. A caller should be able to substitute that answer for the call without changing anything else. Pass in observations such as time, file contents and previous state. Keep the reads and writes where the program meets the outside world.

## Let the dependency decide the expression

Suppose each line contains an optional decimal limit. A missing limit is fine. A malformed limit must keep its error.

```rust
use std::num::{NonZeroU32, ParseIntError};

fn limit(text: Option<&str>) -> Result<Option<NonZeroU32>, ParseIntError> {
    text.map(str::trim).map(str::parse).transpose()
}
```

Read the expression from left to right. Trim a present value. Parse it, including the nonzero constraint. Move the possibility of failure outside the possibility of absence. Calling `ok()` in the middle would silently turn malformed input into a missing value.

| Dependency | Expression | What it means |
| --- | --- | --- |
| A successful value determines the next value | `value.map(f)` | Preserve the other branch. |
| A successful value determines another fallible operation | `value.and_then(f)` or `let x = value?;` | A failure makes that operation unnecessary. |
| An optional input needs a fallible transformation | `input.map(f).transpose()` | Separate absence from failure. |
| Two optional values are needed together | `left.zip(right).map(f)` | Produce a result only when both exist. |
| An alternative costs work | `value.or_else(f)` or `value.unwrap_or_else(f)` | Compute it only on the missing or failed branch. |
| Independent inputs can fail | Partition a traversal or combine a product of results | Keep every relevant error with its origin. |

A binding names an intermediate answer. Use one when it clarifies a lifetime, unit or dependency. Destructure related values together. Prefer a function item to a closure that only forwards its arguments. Capture parameters in a closure when that lets one operation work over several inputs.

## Express selection directly

```rust
fn best_fit(required: u64, available: &[(u32, u64)]) -> Option<u32> {
    available.iter()
        .filter(|&&(_, free)| free >= required)
        .min_by_key(|&&(id, free)| (free, id))
        .map(|&(id, _)| id)
}
```

The predicate decides feasibility. The key ranks feasible choices and breaks ties. The result says whether a choice exists. Changing the ranking changes one expression. Sorting, building an intermediate list or naming a case for each outcome adds no information.

- Use a predicate directly for a yes or no answer. Use `then_some` for an already available value and `then` for deferred work.
- Match when destructuring changes the calculation. Match related inputs as a tuple when the answer depends on their combination. Return each arm's result directly.
- Values that differ in data can use the same function with different inputs. Behavior passed to another operation can be a function or closure. Introduce a sum only when the alternatives carry different facts the caller must handle.
- Keep one meaning per transformation. A chain of `map` calls that assigns to captured variables is a loop with its control flow hidden.

## Choose how much of the input to consume

To parse a whole file and report every bad line, attach the position before partitioning.

```rust
use itertools::Itertools;
use std::num::ParseIntError;

fn weights(text: &str) -> (Vec<u64>, Vec<(usize, ParseIntError)>) {
    text.lines().enumerate()
        .map(|(index, line)| line.trim().parse().map_err(|error| (index + 1, error)))
        .partition_result()
}
```

When the next step depends on every earlier step, the stopping rule changes. A checked total can stop as soon as an addition overflows.

```rust
fn total(weights: impl IntoIterator<Item = u64>) -> Option<u64> {
    weights.into_iter().try_fold(0, u64::checked_add)
}
```

- `find_map`, `any` and `all` stop as soon as the answer is known. An iterator adaptor is lazy. Its consumer determines which calls actually happen.
- `filter_map` intentionally omits inputs. `flat_map` expands each input into zero or more outputs. Flattening an iterator of results also loses its errors.
- Use `sum`, `min_by_key`, `partition`, `collect` or a library grouping operation when they express the reduction. Reserve `fold` for a genuine recurrence. Return the next accumulator from the previous one.
- `successors` generates a sequence from a seed and a stopping rule. `scan` can emit an answer different from its internal state. A returned `None` ends ordinary consumption. Skipping an output while continuing needs a separate representation.
- Repeated membership tests call for a set. Repeated joins call for an index. Decide how duplicate keys combine before collecting into a map. Borrow keys that live as long as the index.

## Compose effects at the boundary

A loader reads bytes. A parser turns bytes into values. A decision computes changes from two values. A writer applies those changes. Put the effectful calls where their order, failure and cancellation can be seen together.

```rust
use std::{io, path::Path};

fn changed(path: &Path, desired: &[u8]) -> io::Result<bool> {
    std::fs::read(path).map(|current| current != desired)
}
```

An unreadable path here is an error. A caller that treats a missing file as a creation request can match `ErrorKind::NotFound` at the read boundary and leave every other failure intact.

Group independent futures with `join!`. Apply the same distinction as for synchronous results once they finish. For a stream of independent operations, choose a concurrency bound from the resource being used and retain each input's identity through completion. Ordered consumption, concurrent execution and short-circuiting are separate choices. Dropping a pending future ends this caller's wait. The external operation may already have taken effect.
