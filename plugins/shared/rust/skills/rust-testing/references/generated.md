# [GENERATED]

`proptest` draws inputs from strategies, runs a property over each, and shrinks a failing input to the simplest one it prints.

## [01]-[PROPERTIES]

`#[property_test]` (feature `attr-macro`) turns a function over drawn arguments into one test, its body returning `()`:

```rust
const RADIX: u64 = 1 << 10;
const SCALES: &[(Unit, u64)] = &[
    (Unit::B, 1),
    (Unit::KiB, RADIX),
    (Unit::MiB, RADIX.pow(2)),
    (Unit::GiB, RADIX.pow(3)),
];

#[property_test]
fn largest_exact_unit_preserves_its_count(
    #[strategy = (0..RADIX, 1..RADIX)] digits: (u64, u64),
    #[strategy = select(SCALES)] scale: (Unit, u64),
) {
    let (high, low) = digits;
    let (unit, factor) = scale;
    let count = high * RADIX + low;
    let bytes = count * factor;
    prop_assert_eq!(Size::largest(bytes), Size { count, unit }, "{bytes} bytes");
}

#[property_test]
fn size_text_preserves_any_byte_count(bytes: u64) {
    let text = Size::largest(bytes).to_string();
    prop_assert_eq!(parsed(&text), Ok(bytes), "{text}");
}
```

The unit scales come from the binary unit definitions. A nonzero low digit makes the count indivisible by 1024, so multiplying by the chosen scale makes that unit maximal by construction. Add explicit rows for zero, exact thresholds, and the largest supported count. The round trip draws from the full input domain. The first property detects a selector that always returns bytes.

- Arguments take `#[strategy = <expr>]` or draw `any::<T>()`, and a failure prints them as `<Function>Args { <argument>: .. }`
- `#[property_test]` adds `#[test]` itself, and a second `#[test]` registers the test twice
- `prop_assert!` forms return a failed case, and `?` lifts any `Error` into one through proptest's blanket `From`
- Answers hard to compute are drawn first and recovered from an input built from them (a polynomial from its roots), in place of a second solver
- Use `prop_assert!(relative_eq!(..))` for approximate equality over floats and supported containers. `Result<T, E>` requires both branches to implement the comparison. Use a typed error assertion when errors have exact equality
- Syntax `syn` cannot parse (`gen` forms) sits in a function the body calls, as `#[property_test]` and `#[rstest]` refuse it with an unrelated error

Bodies rebuild each form on the left to the form beside it:

| [INDEX] | [FOUND]                                                     | [REBUILD]                                                             |
| :-----: | :---------------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | `TestCaseError::fail(<error text>)` in `map_err` before `?` | `?`, collected errors through `map_err(Failure::from)?`               |
|  [02]   | Runtime built in a property or state-machine hook           | `RUNTIME.block_on(..)` on a current-thread `LazyLock<Runtime>` static |
|  [03]   | `proptest!` block                                           | `#[property_test]`                                                    |
|  [04]   | `-> Result<(), TestCaseError>` with a closing `Ok(())`      | Body returning `()`, as the macro adds its closing `Ok`               |

## [02]-[STRATEGIES]

Strategies draw the domain type itself and build only valid inputs, as each filtered draw counts toward a reject limit that aborts the test:

| [INDEX] | [NEED]                        | [FORM]                                                             |
| :-----: | :---------------------------- | :----------------------------------------------------------------- |
|  [01]   | Values at and beside a limit  | `prop_oneof![Just(limit), Just(limit + 1), 0..limit]`              |
|  [02]   | Weighted kinds                | `prop_oneof![3 => made(), 1 => kept()]`                            |
|  [03]   | Draw sized by an earlier draw | `(1_usize..8).prop_flat_map(\|n\| (Just(n), vec(any::<u8>(), n)))` |
|  [04]   | Collisions between draws      | `select(vec!["a", "ab", "Ab"])`, a regex over a small alphabet     |
|  [05]   | Index into a drawn collection | `any::<Index>()` with `.index(len)` or `.get(&slice)`              |
|  [06]   | Text of a grammar             | `"[a-z](-?[a-z0-9]){0,6}"` as a `&str` strategy                    |
|  [07]   | Recursive value               | `leaf.prop_recursive(depth, size, branch, \|inner\| ..)`           |

- `prop_oneof!` arms run from simplest to widest, as a failure shrinks toward earlier arms
- `prop_filter` and `prop_filter_map` reject locally and `prop_assume!` globally, each for a domain no generating form reaches
- Give a boundary that must run on every invocation a named example or a separate property with its own strategy
- Set and map strategies redraw each colliding element as a local reject, so an element domain smaller than the minimum size aborts the test
- Types the test crate declares derive `Arbitrary` through `proptest-derive`, each `#[proptest(..)]` expression a quoted string
- Derived impls name `proptest` by that crate name, so the test crate depends on it directly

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
- `PROPTEST_DISABLE_FAILURE_PERSISTENCE` (any value) in `.cargo/config.toml` `[env]` turns off seed files for suites that keep shrunk regressions as named cases
- Record the shrunk input as a `#[case]` row when it represents a behavior the suite should always exercise
- Random fixture data outside proptest comes from `rand::rngs::ChaCha8Rng::seed_from_u64(<seed>)`, as `StdRng` can change its stream in any release

## [04]-[MODELS]

`proptest-state-machine` runs a drawn sequence of steps on the system and on a reference model, then shrinks a failing sequence:

```rust
#[derive(Debug, Clone)]
enum Step {
    Reserve(u64),
    Refuse(u64),
    Release(u64),
}

struct Held;

impl ReferenceStateMachine for Held {
    type State = u64;
    type Transition = Step;

    fn init_state() -> BoxedStrategy<u64> {
        Just(0).boxed()
    }

    fn transitions(held: &u64) -> BoxedStrategy<Step> {
        let left = CAPACITY - held;
        prop_oneof![
            (0..=left).prop_map(Step::Reserve),
            Just(Step::Refuse(left + 1)),
            (0..=held + 1).prop_map(Step::Release),
        ]
        .boxed()
    }

    fn preconditions(held: &u64, step: &Step) -> bool {
        match *step {
            Step::Reserve(asked) => asked <= CAPACITY - held,
            Step::Refuse(asked) => asked > CAPACITY - held,
            Step::Release(_) => true,
        }
    }

    fn apply(held: u64, step: &Step) -> u64 {
        match *step {
            Step::Reserve(asked) => held + asked,
            Step::Refuse(_) => held,
            Step::Release(freed) => held.saturating_sub(freed),
        }
    }
}

struct Ledger;

impl StateMachineTest for Ledger {
    type SystemUnderTest = Budget;
    type Reference = Held;

    fn init_test(_: &u64) -> Budget {
        Budget::new(CAPACITY)
    }

    fn apply(mut budget: Budget, held: &u64, step: Step) -> Budget {
        match step {
            Step::Reserve(asked) => assert_eq!(budget.try_reserve(asked), Ok(()), "reserve {asked}"),
            Step::Refuse(asked) => assert_eq!(
                budget.try_reserve(asked),
                Err(Refusal { asked, left: CAPACITY - held }),
                "reserve {asked} with {held} held",
            ),
            Step::Release(freed) => budget.release(freed),
        }
        budget
    }

    fn check_invariants(budget: &Budget, held: &u64) {
        assert_eq!(budget.remaining(), CAPACITY - held);
    }
}

prop_state_machine! {
    #[test]
    fn budget_holds_what_its_model_holds_after_every_step(sequential 1..40 => Ledger);
}
```

`Budget::try_reserve` updates the owned budget on success or returns `Refusal` with the amount requested and remaining. Release saturates at an empty budget. `CAPACITY` is a fixed `u64` below `u64::MAX`. Each step checks the response and the model compares remaining capacity through the public accessor, including after a refusal.

- `transitions` builds accepted reservations and requests just outside the current capacity as distinct cases with different expected outcomes
- `StateMachineTest::apply` receives the model's state after the step, and `check_invariants` runs on the initial state and after every step
- Model steps return the next state by value (`Model { field, ..state }`), collection fields through a persistent map's `update` (`imbl::OrdMap`)
- `StateMachineTest` takes a unit type local to the test crate, as the orphan rule refuses an impl for the production type there
- Hooks report a broken postcondition by panicking, as `apply` and `check_invariants` return no result
- Draw legal steps from the current state. Declare state-dependent preconditions for shrink replay, since shrinking or removing an earlier step can change whether a later request fits
- Sequence ranges start at 1, as a drawn length of 0 overflows in a debug build
