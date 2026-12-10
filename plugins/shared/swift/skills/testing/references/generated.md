# [GENERATED]

`PropertyBased` runs shrinking property checks inside Swift Testing tests over composable generators and emits a replayable base64 seed on failure. Use `../SKILL.md` for example-based `@Test(arguments:)` tables.

## [01]-[CHECKS]

`await propertyCheck(count:input:perform:)` draws fresh inputs `count` times (default `100`), stopping at the first failing iteration:

```swift
@Test(arguments: [FloatingPointRoundingRule.down, .up])
func splitsEveryTotalIntoExactShares(rounding: FloatingPointRoundingRule) async {
    let amounts = Gen.int(in: 1...10_000)
    let shares = Gen.int(in: 1...16)
    await propertyCheck(input: amounts, shares) { total, parts in
        let base = total / parts
        let remainder = total % parts
        let distributed = (0..<parts).map { index in base + (index < remainder ? 1 : 0) }
        expectNoDifference(distributed.reduce(0, +), total)
    }
}
```

- Pass up to 10 generators directly to `input:` or combine records via `zip(...)` mapped onto typed structs
- Each iteration seeds a fresh `Xoshiro` from `SystemRandomNumberGenerator` and prints the failing seed on error
- Thrown errors inside the closure fail the iteration automatically

| [INDEX] | [TRAIT]                                                  | [SCOPE]     | [BINDS]                                    |
| :-----: | :------------------------------------------------------- | :---------- | :----------------------------------------- |
|  [01]   | `.fixedSeed("<base64>")` or `.fixedSeed(s1, s2, s3, s4)` | Test        | Exact generator state of failing iteration |
|  [02]   | `.shrinking` / `.shrinking(false)`                       | Test, suite | Shrink search after initial failure        |
|  [03]   | `.maximumAttempts(n)`                                    | Test, suite | Rejection budget for `.filter` generators  |

## [02]-[GENERATORS_AND_WEIGHTS]

Built-in generators combine drawing and shrinking automatically; use `Gen.frequency` to ensure edge limits receive explicit weight:

| [INDEX] | [GENERATOR]                                      | [DRAWS]                           | [SHRINKS]                         |
| :-----: | :----------------------------------------------- | :-------------------------------- | :-------------------------------- |
|  [01]   | `Gen.int(in:)`, `Gen.int64(in:)`, `Gen.uint64()` | Integer in finite range           | Toward zero within range          |
|  [02]   | `Gen.double(in:)`                                | Finite floating-point value       | Toward zero within range          |
|  [03]   | `Gen.bool`, `Gen.bool(rate)`                     | Boolean at given probability      | To `false`                        |
|  [04]   | `.array(of:)`, `.string(of:)`                    | Length in range, then elements    | Shorter length, then shrunk items |
|  [05]   | `.set(ofAtMost:)`, `.dictionary(ofAtMost:)`      | Bounded deduplicated collections  | Via underlying array shrinker     |
|  [06]   | `.optional`, `.optional(valueRate:)`             | `nil` or wrapped generated value  | Inner value, then `nil`           |
|  [07]   | `zip(...)`, `.pair`, `.simd2`                    | Independent compound values       | One coordinate at a time          |
|  [08]   | `Gen.oneOf(...)`, `Gen.frequency(...)`           | Uniform or weighted branch choice | Within chosen branch              |
|  [09]   | `.map`, `.compactMap`, `.filter`                 | Transformed or accepted values    | Underlying draw, skipping rejects |
|  [10]   | `Gen.always`, `Gen<T>.case`, `Gen.element(of:)`  | Constant, case, or list element   | None                              |

- Construct valid inputs directly via `.map` instead of heavy `.filter` loops that risk `GeneratorError.runLimitExceeded`
- Include `Gen.always` rows in `Gen.frequency` for boundary zeros, empty strings, Unicode combining marks, and max limits

## [03]-[SHRINKING_REPLAY_AND_SEEDED_RANDOM]

When a check fails, `PropertyBased` shrinks inputs deterministically and prints `.fixedSeed("<base64>")`:
1. Apply printed `.fixedSeed("<base64>")` temporarily on the failing `@Test` to observe the minimal shrunk counterexample
2. Promote the minimal counterexample into a permanent named `@Test` case before fixing production code
3. Remove `.fixedSeed`, which runs one iteration and records an issue once the property holds, and fold the edge class into a `Gen.frequency` branch
4. Inject random sources through `inout some RandomNumberGenerator` in production code so tests pass deterministic `Xoshiro`:

```swift
func computeRetryOffsets(count: Int, using generator: inout some RandomNumberGenerator) -> [Int] {
    (0..<count).map { _ in Int.random(in: 5...50, using: &generator) }
}

func sampleOffsets(seed: UInt64) -> [Int] {
    var generator = Xoshiro(seed: (seed, 1, 2, 3))
    return computeRetryOffsets(count: 4, using: &generator)
}
```

- Disable shrinking with `.shrinking(false)` when checks mutate external filesystem artifacts across iterations
- Keep at least one nonzero word alongside drawn `Gen.uint64()` seeds in `Xoshiro(seed:)` because all-zero state emits zero forever
