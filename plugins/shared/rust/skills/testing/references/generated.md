# [GENERATED]

`proptest` draws inputs from strategies, runs a property over each, and shrinks a failing input to the simplest one it prints.

## [01]-[PROPERTIES]

`#[property_test]` (feature `attr-macro`) turns a function over drawn arguments into one test:

```rust
fn factor(unit: Unit) -> u64 {
    match unit {
        Unit::B => 1,
        Unit::KiB => 1 << 10,
        Unit::MiB => 1 << 20,
        Unit::GiB => 1 << 30,
    }
}

fn byte_counts() -> impl Strategy<Value = u64> {
    prop_oneof![Just(0), Just((1 << 10) - 1), Just(1 << 10), Just(u64::MAX), (0_u64..1 << 20, select(Unit::VARIANTS)).prop_map(|(count, unit)| count * factor(unit)), any::<u64>()]
}

#[property_test]
fn size_in_its_largest_unit_reads_back_as_its_bytes(#[strategy = byte_counts()] bytes: u64) {
    let size = Size::largest(bytes);
    prop_assert_eq!(parsed(&size.to_string()), Ok(bytes), "`{}`", size);
    prop_assert_eq!(
        (size.count * factor(size.unit), Some(size.unit)),
        (bytes, Unit::VARIANTS.iter().copied().filter(|unit| bytes % factor(*unit) == 0).max_by_key(|unit| factor(*unit))),
        "`{}` states its bytes in the largest unit dividing them",
        size
    );
}
```

`Size::largest` states bytes as a count in the largest unit dividing them, `Unit::VARIANTS` comes from `strum::VariantArray`, and `factor` writes each unit's definition apart from the code under test:
- Round trips pass on a degenerate output (every size rendered in bytes), so a relation stating the output's form joins each one
- Arguments take `#[strategy = <expr>]` or draw `any::<T>()`, and a failure prints them as `<Function>Args { <argument>: .. }`
- `#[property_test]` adds `#[test]` itself, and a second `#[test]` registers the test twice
- `prop_assert!` forms return a failed case, and `?` lifts any `Error` into one through proptest's blanket `From`, both in a body returning `()`
- `approx` macros compare arrays, slices, `Vec`, tuples, `Option`, and `Result` whole, so one `prop_assert!(relative_eq!(..))` holds a float result
- Syntax `syn` cannot parse (`gen` forms) sits in a function the body calls, as `#[property_test]` and `#[rstest]` refuse it with an unrelated error

Bodies rebuild each form on the left to the form beside it:

| [INDEX] | [FOUND]                                                     | [REBUILD]                                                             |
| :-----: | :---------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | `TestCaseError::fail(<error text>)` in `map_err` before `?` | `?`, collected errors through `map_err(Failure::from)?`               |
|  [02]   | Runtime built in a property or state-machine hook           | `RUNTIME.block_on(..)` on a current-thread `LazyLock<Runtime>` static |

## [02]-[STRATEGIES]

Strategies draw the domain type itself and build only valid inputs, as each filtered draw counts toward a reject limit that aborts the test:

| [INDEX] | [NEED]                        | [FORM]                                                             |
| :-----: | :---------------------------- | :----------------------------------------------------------------- |
|  [01]   | Values at and beside a limit  | `prop_oneof![Just(limit), Just(limit + 1), 0..limit]`              |
|  [02]   | Weighted kinds                | `prop_oneof![3 => made(), 1 => kept()]`                            |
|  [03]   | Draw sized by an earlier draw | `(1_usize..8).prop_flat_map(\|n\| (Just(n), vec(any::<u8>(), n)))` |
|  [04]   | Collisions between draws      | `select(vec!["a", "ab", "Ab"])`, a regex over a small alphabet     |
|  [05]   | One of fixed domain values    | `select(vec![<value>, <value>])`                                   |
|  [06]   | Optional value, weighted      | `proptest::option::weighted(0.75, inner)`                          |
|  [07]   | Ordered subset of a list      | `subsequence(list, 0..=4)`                                         |
|  [08]   | Index into a drawn collection | `any::<Index>()` with `.index(len)` or `.get(&slice)`              |
|  [09]   | Text of a grammar             | `"[a-z](-?[a-z0-9]){0,6}"` as a `&str` strategy                    |
|  [10]   | Recursive value               | `leaf.prop_recursive(depth, size, branch, \|inner\| ..)`           |
|  [11]   | Named reusable strategy       | Function returning `impl Strategy<Value = <type>>`                 |

- `prop_oneof!` arms run from simplest to widest, as a failure shrinks toward earlier arms
- `prop_filter` and `prop_filter_map` reject locally and `prop_assume!` globally, each for a domain no generating form reaches
- Strategies shaped onto named classes (limits, collisions) take a test finding each class in a `TestRunner::deterministic()` sample
- Set and map strategies redraw each colliding element as a local reject, so an element domain smaller than the minimum size aborts the test

Strategies rebuild each form on the left to the form beside it:

| [INDEX] | [FOUND]                                                    | [REBUILD]                                                     |
| :-----: | :--------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Drawn `bool` or index choosing between values              | `select(vec![x, y])` drawing the value                        |
|  [02]   | `Just` arms or `select(vec![..])` listing every variant    | `select(<Enum>::VARIANTS)` through `strum::VariantArray`      |
|  [03]   | One strategy written twice in a tuple                      | `array::uniform(strategy)` bound as `[first, second]`         |
|  [04]   | `impl Strategy<Value = Result<T, E>>` read in the property | `Value = T` drawn in its valid domain, else `prop_filter_map` |

## [03]-[CONFIGURATION]

Configuration comes from the test, the environment, or `.cargo/config.toml`:
- `config = ProptestConfig::with_cases(<n>)` on `#[property_test]` sets the case count, other fields updating over it
- Fields a test leaves unstated read their `PROPTEST_<FIELD>` variable, a fixed `PROPTEST_RNG_SEED` repeating every draw of a run
- Stated fields beat their variable under `#[property_test]`, and `proptest!` and `prop_state_machine!` apply each set variable over them
- `PROPTEST_DISABLE_FAILURE_PERSISTENCE` (any value) in `.cargo/config.toml` `[env]` turns off seed files, as they replay cases no reader reviews
- Failures print their shrunk input, which becomes a `#[case]` row beside the property
- Random fixture data outside proptest comes from `rand::rngs::ChaCha8Rng::seed_from_u64(<seed>)`, as `StdRng` can change its stream in any release

## [04]-[MODELS]

`proptest-state-machine` runs a drawn sequence of steps on the system and on a reference model, then shrinks a failing sequence:

```rust
#[derive(Debug, Clone)]
enum Step {
    Reserve(u64),
    Release(u64),
}

struct Held;

impl ReferenceStateMachine for Held {
    type State = u64;
    type Transition = Step;

    fn init_state() -> BoxedStrategy<u64> { Just(0).boxed() }

    fn transitions(held: &u64) -> BoxedStrategy<Step> { prop_oneof![(0..=CAPACITY - held + 1).prop_map(Step::Reserve), (0..=held + 1).prop_map(Step::Release)].boxed() }

    fn apply(held: u64, step: &Step) -> u64 {
        match *step {
            Step::Reserve(asked) => held.checked_add(asked).filter(|next| *next <= CAPACITY).unwrap_or(held),
            Step::Release(freed) => held.saturating_sub(freed),
        }
    }
}

struct Ledger;

impl StateMachineTest for Ledger {
    type SystemUnderTest = Budget;
    type Reference = Held;

    fn init_test(_: &u64) -> Budget { Budget { capacity: CAPACITY, held: 0 } }

    fn apply(budget: Budget, held: &u64, step: Step) -> Budget {
        match step {
            Step::Reserve(asked) => budget
                .reserved(asked)
                .inspect_err(|refusal| assert_eq!(*refusal, Refusal { asked, left: CAPACITY - held }, "{asked} asked with {held} held after the step"))
                .unwrap_or(budget),
            Step::Release(freed) => budget.released(freed),
        }
    }

    fn check_invariants(budget: &Budget, held: &u64) {
        assert_eq!(budget.held, *held, "held bytes equal the model's");
    }
}

prop_state_machine! {
    #[test]
    fn budget_holds_what_its_model_holds_after_every_step(sequential 1..40 => Ledger);
}
```

`Budget` holds a `capacity` and the bytes `held`, `reserved(&self, ..)` returns the next budget or a `Refusal` naming the bytes asked and left, and `CAPACITY` is a `u64` const:
- `transitions` draws from the model's state, each amount reaching one past what the state allows, where a refusal or a saturation occurs
- `StateMachineTest::apply` receives the model's state after the step, and `check_invariants` runs on the initial state and after every step
- Model steps return the next state by value (`Model { field, ..state }`), collection fields through a persistent map's `update` (`imbl::OrdMap`)
- Refusable model steps compute `Option<State>` (`fn <step>(&self, ..) -> Option<Self>` on a record), which `apply` reads through `.unwrap_or(state)`
- `StateMachineTest` takes a unit type local to the test crate, as the orphan rule refuses an impl for the production type there
- Hooks report a broken postcondition by panicking, as `apply` and `check_invariants` return no result
- `preconditions` refuses a drawn step as a local reject, so `transitions` draws from the state in place of a precondition filtering its draws
- Sequence ranges start at 1, as a drawn length of 0 overflows in a debug build

## [05]-[DERIVED]

`proptest-derive` writes `Arbitrary` for a type the test crate declares (a step enum, an input record):
- `#[proptest(strategy = "<expr>")]`, `value`, `regex`, and `filter` take their expression as a quoted string
- `#[proptest(weight = <weight>)]` weights a variant, and `#[proptest(skip)]` drops it
- `#[proptest(params = "<type>")]` replaces the parameters, read as `params` inside each expression and filled through `any_with`
- Derived impls name `proptest` by that crate name, and the test crate depends on `proptest` directly
