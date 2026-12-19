# [ITERATORS]

## [01]-[PIPELINES]

Pipeline steps take the member named for them:

| [INDEX] | [STEP]                                    | [FORM]                                                            |
| :-----: | :---------------------------------------- | :---------------------------------------------------------------- |
|  [01]   | Read each fixed window of a slice         | `<[T]>::array_windows::<N>()`, binding `&[before, after]`         |
|  [02]   | Read each fixed window of an iterator     | `Itertools::array_windows`, `circular_array_windows` to wrap      |
|  [03]   | Merge adjacent items a rule joins         | `coalesce`                                                        |
|  [04]   | Keep items through the first refused      | `take_while_inclusive`                                            |
|  [05]   | Join keys across a sorted pair            | `merge_join_by`                                                   |
|  [06]   | Merge many sorted sequences               | `kmerge_by`                                                       |
|  [07]   | Keep the `k` least by a key               | `k_smallest_relaxed_by_key`                                       |
|  [08]   | Take the one item a filter leaves         | `exactly_one`, `collect_array::<N>` for `N`                       |
|  [09]   | Join or pair 2 iterables                  | `iter::chain(kept, added)`, `iter::zip(left, right)`              |
|  [10]   | Group items into `[T; N]` and back        | `array_chunks`, `as_chunks`, `Vec::into_chunks`, `as_flattened`   |
|  [11]   | Split items into a collection each        | `collect::<(Vec<_>, BTreeSet<_>)>()`, `partition_map`             |
|  [12]   | Collect at least one item or none         | `try_into_nonempty_iter`                                          |
|  [13]   | Build a `Vec` from each index             | `Vec::from_fn`                                                    |
|  [14]   | Join arms yielding different iterators    | `Either::Left(iter::once(x))`, `Either::Right(items.into_iter())` |
|  [15]   | Apply one step to a fixed set             | `[left, right].map`, `try_map` (`array_try_map`)                  |
|  [16]   | Pair each item with every later one       | `array_combinations::<2>`                                         |
|  [17]   | Zip the common prefix of 3 or more inputs | `izip!` yielding one flat tuple                                   |
|  [18]   | Number items in a target integer type     | `iter::zip(0_u32.., items)`                                       |
|  [19]   | Treat the first or last item apart        | `with_position`                                                   |
|  [20]   | Take the first match, else the first      | `find_or_first`                                                   |
|  [21]   | Draw random values a seed reproduces      | `ChaCha8Rng::seed_from_u64(seed).random_iter::<T>()`              |

Gaps in a sorted series are the instants each window expects before its next reading:

```rust
pub fn missing(step: Step, readings: &[Reading]) -> impl Iterator<Item = Timestamp> {
    readings.array_windows().flat_map(move |[before, after]| before.at.series(step.into_inner()).skip(1).take_while(|at| *at < after.at))
}
```

`Step` is a `Copy` `nutype` over a positive `Span`, as `Timestamp::series` over an empty or negative one never passes `after`:
- Slice `array_windows` borrows each window and keeps `ExactSizeIterator`, and `Itertools::array_windows` clones each item into its windows
- `map_windows` (`iter_map_windows`) lends each window of an iterator of non-`Clone` items to a closure, cloning none
- `coalesce` compares each merged item with the next, and ranges sorted by start merge every overlap in one pass
- `exactly_one` returns an error that iterates every input item, none lost to the test
- `as_chunks` returns a remainder beside its chunks, `array_chunks` (`iter_array_chunks`) through `into_remainder`
- `Vec::into_chunks` (`vec_into_chunks`) drops the remainder, and a domain that keeps or refuses one takes `as_chunks`
- `k_smallest_relaxed_by_key` holds at most `2k` items
- `select_nth_unstable_by(k, cmp)` puts the least `k` items before rank `k` for `k < len`. The right slice's minimum gives the next rank
- Break ties by input index for deterministic membership. Sort the selected prefix only when callers need it ordered
- `zip` stops at the shorter input. Store rows together or derive columns from a shared shape when every item needs a counterpart

Forms restating a step rebuild to its member:

| [INDEX] | [FOUND]                                                      | [REBUILD]                                                   |
| :-----: | :----------------------------------------------------------- | :---------------------------------------------------------- |
|  [01]   | `try_collect::<C>()`, ambiguous beside an `Itertools` import | `collect::<Result<C, _>>()`, `collect::<Option<C>>()`       |
|  [02]   | `Iterator::try_collect::<C>(&mut items)` and its gate        | `collect::<Result<C, _>>()`, with no gate or `&mut` binding |
|  [03]   | `try_collect` over `par_iter` or `NonEmptyIterator` items    | `collect::<Result<Vec<_>, _>>()`, `Result<NEVec<_>, _>`     |
|  [04]   | `process_results(\|items\| items.collect())`                 | `collect::<Result<C, _>>()`                                 |
|  [05]   | `tuple_windows`, `circular_tuple_windows` binding `(a, b)`   | `array_windows`, `circular_array_windows` binding `[a, b]`  |
|  [06]   | `items.clone()` of a pipeline walked twice                   | `let items = \|\| <pipeline>;`, each walk calling `items()` |

## [02]-[TRAVERSALS]

Traversals take the adapter their per-item work names:

| [INDEX] | [WORK]                                | [FORM]                                                            |
| :-----: | :------------------------------------ | :---------------------------------------------------------------- |
|  [01]   | Each item into a foreign bulk sink    | `Extend`, `extend`, or the sink's batch entry, with no closure    |
|  [02]   | Foreign effect per item               | `for_each`, `try_for_each` where an effect fails                  |
|  [03]   | Stop with a value                     | `find_map`, `position`, `any`, `try_fold` over `ControlFlow`      |
|  [04]   | State each item reads and yields      | `scan`                                                            |
|  [05]   | Cursor advanced from the last value   | `iter::successors(Some(first), step)`                             |
|  [06]   | Pull while the source has more        | `iter::from_fn(move \|\| source.more().then(\|\| source.next()))` |
|  [07]   | Pull once, then while a flag allows   | `iter::chain([first], iter::from_fn(\|\| (!stop()).then(poll)))`  |
|  [08]   | Nodes reached from starts in a graph  | `Dfs::from_parts(starts, graph.visit_map()).iter(&graph)`         |
|  [09]   | Nodes reached through successor calls | `pathfinding` `dfs_reach(start, successors)`                      |

Iterators built by hand take the std constructor over the state they carry:
- Structs implementing `Iterator` built at one site are `iter::from_fn` or `iter::successors` over the state the struct held
- `map` preserves its source's length bounds. `filter` lowers the minimum to zero. `from_fn` promises neither a length nor reverse traversal
- `size_hint` describes remaining items. The collecting type decides how much storage to reserve

## [03]-[ACCUMULATION]

Results built across items come from the collect family or a by-value fold, the form decided by what later steps read:
- Records grown across items fold by value (`fold(init, |state, item| State { count: state.count + 1, ..state })`)
- Collect into the final sequence once. Use a persistent vector when readers retain earlier versions while building later ones
- Fields read from one collected set derive one by one after it (`reduce(f64::min)`, `sum`)
- Owned buffers the size of the output fold in place (`fold(limits, |mut limits, row| { Zip::from(&mut limits).and(row).for_each(..); limits })`)
- Scatters to computed indices fold into one buffer allocated before the fold
- Foreign handles with no iterator constructor and `&mut` writes alone (path builders, union-find, writers) take their calls in a `for_each` or fold
- Graphs build from their element iterator (`StableDiGraph::from_elements`), in place of a `for_each` adding each node and edge
- Cheap per-item outputs `flat_map` into one `collect`, and `concat` of per-item vectors serves items whose work (a solver step) dwarfs an allocation

| [INDEX] | [FOUND]                                                   | [REBUILD]                                                                |
| :-----: | :-------------------------------------------------------- | :----------------------------------------------------------------------- |
|  [01]   | Fold pushing each item into an owned `Vec`                | `map(..).collect::<Vec<_>>()`                                            |
|  [02]   | `coalesce` collecting the merged run anew each step       | Slice `chunk_by` over borrowed parts, each run flattened lazily          |
|  [03]   | Fold returning a new buffer each step (`par_map_collect`) | Fold writing its owned buffer (`Zip::from(&mut limits)`, `par_for_each`) |
|  [04]   | Every step's output collected, then grouped and reshaped  | `try_fold` adding each step into its output (`column_mut(c).scaled_add`) |

## [04]-[FIXED_FIELDS]

Text with fixed fields splits into an array through `collect_array`, and one array pattern names each field:

```rust
#[must_use]
pub fn pinned<'list>(name: &str, list: &'list str) -> Option<(&'list str, &'list str)> {
    list.lines().find_map(|line| {
        let [named, version, digest] = line.split_ascii_whitespace().collect_array()?;
        (named == name).then_some((version, digest))
    })
}
```

Each line of `list` holds a name, a version, and a digest:
- `collect_array` returns `None` for a line holding fewer or more than `N` fields
- `next_chunk::<N>()` (`iter_next_chunk`) reads a record's leading `N` fields, its `Err` holding the fields a short record had
- Leading tokens parse as one array: `tokens.next_chunk::<2>().map_err(..)?.try_map(str::parse)`
- Keyed lines read through `strip_prefix` chained by `?` (`line.strip_prefix(key)?.strip_prefix('=')`)

## [05]-[GROUPING]

Keyed groups over an unordered input fold per key without building the groups, and runs over an ordered input are borrowed chunks:

```rust
#[must_use]
pub fn latest(readings: &[Reading]) -> HashMap<SensorId, &Reading> { readings.iter().into_grouping_map_by(|reading| reading.sensor).max_by_key(|_, reading| reading.at) }

pub fn sessions(gap: SignedDuration, events: &[Event]) -> impl Iterator<Item = &[Event]> { events.chunk_by(move |before, after| after.at.duration_since(before.at) <= gap) }
```

`Reading` holds `sensor` and `at`, and `Event` holds `at`:
- `into_grouping_map_by` keeps one accumulator per key, reduced through `max_by_key`, `minmax_by_key`, `sum`, or `fold`, or gathered by `collect`
- `into_group_map_by` keeps every member for a consumer reading members
- Itertools `chunk_by` groups runs of an iterator, its groups borrowing the `ChunkBy` value inside the function creating it

## [06]-[UNFOLDS]

Cursors whose next step consumes input the previous item sized are `successors` over a step returning each item beside the rest of its input:

```rust
fn split(rest: &[u8]) -> Option<Result<(&[u8], &[u8]), WireError>> {
    rest.split_first().map(|(&length, body)| body.split_at_checked(usize::from(length)).ok_or(WireError::Truncated { declared: length, available: body.len() }))
}

pub fn frames(bytes: &[u8]) -> impl Iterator<Item = Result<&[u8], WireError>> {
    iter::successors(split(bytes), |step| step.as_ref().ok().and_then(|&(_, rest)| split(rest))).map_ok(|(frame, _)| frame)
}

pub fn longest(bytes: &[u8]) -> Result<Option<usize>, WireError> { frames(bytes).process_results(|decoded| decoded.map(<[u8]>::len).max()) }
```

Frames borrow `bytes` with no copy, and `longest` collects nothing:
- Decoders yield the failure that ends their input as their last item, as a step after an `Err` is `None`
- `process_results` joins a per-item check with an infallible reduction (`min`, `sum`, `unzip`) in one pass, returning the first failure
- `map_ok`, `filter_ok`, and `flatten_ok` transform successes for a consumer handling each failure as it arrives
- Cursors a package advances through a context argument (a walker's `next(&graph)`) iterate through its adapter (`Walker::iter(walker, &graph)`)
- `take_while` drops the first item its test refuses, and `peeking_take_while` over a `Peekable` leaves it for the next read

## [07]-[PARALLELISM]

Independent CPU work runs through the parallel form of its sequential member (`par_iter`, `par_chunk_by`, `par_array_windows`):

```rust
#[must_use]
pub fn fingerprints(blobs: &[Blob]) -> Validated<Vec<Fingerprint>, StoreError> {
    blobs.par_iter().map(|blob| Fingerprint::try_from(blob).map_err(|source| StoreError::Fingerprint { blob: blob.id, source })).collect()
}
```

Every blob runs to its outcome under the `rayon` feature of `validated`, successes in source order and failures in completion order:
- Ordered failures, split outputs, keyed maps, and partial summaries (a t-digest) collect one `Vec` in parallel, then build on one thread
- Functions reading order bound `IntoParallelIterator<Iter: IndexedParallelIterator>`
- Independent computations run through `rayon::join` or a parallel iterator, where each `rayon::scope` spawn heap-allocates its job
- `map_init` and `for_each_init` build a non-`Sync` handle or a scratch buffer once per rayon job, and one thread runs many jobs
- `par_bridge` serves a source that cannot split and yields in no input order, and a slice takes `par_iter`
- `flat_map_iter` keeps short inner work sequential inside each parallel job
- Accumulations fold per job (`fold(Vec::new, ..)`) and merge once through `reduce`, and buffer-sized partials fold in place
- Random draws reproducible across runs seed one `ChaCha8Rng` per chunk of `par_chunks(..).enumerate()`, `set_stream(index)` over one seed
- Floating sums reproducible across runs fold fixed chunks through `fold_chunks`, collect the partials, and add them in order
- Parallel tree walks take `walk_tree_prefix` or `walk_tree_postfix` over a function returning each node's children
- Grid kernels take `ArrayView<'_, T, D>` with `D: Dimension`, and one `Zip::from(view).par_map_collect(..)` serves a row, a plane, and a volume
- `ndarray` collects a new array from a `Zip` and has no in-place collect, and a buffer reused across rounds stays a `&mut` target
