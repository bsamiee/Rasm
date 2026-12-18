# [GENERATED]

`PropertyBased` draws inputs inside a Swift Testing test, shrinks a failing one, and prints a seed replaying it. Property checks join written rows where one sentence states a rule every output keeps, and rows stay for each limit a specification names. Snippets test example code: `merged` joins overlapping ranges, and `Ring` is a fixed-capacity queue value dropping its oldest element, with `pushing(_:)`, `popped()` answering its first element and the rest, and `elements`.

## [01]-[PROPERTIES]

One property accepts many wrong functions, so a suite holds a fact for each way an output can be wrong:

```swift
struct MergedTests {
    let spans = zip(Gen.int(in: 0...30), Gen.int(in: 0...9)).map { $0...($0 + $1) }.array(of: 0...12)

    @Test func mergedSpansNeverTouch() async {
        await propertyCheck(input: spans) { spans in
            let merged = merged(spans)
            #expect(merged.adjacentPairs().filter { $0.upperBound >= $1.lowerBound }.map(\.0) == [])
        }
    }

    @Test func mergingKeepsEveryPoint() async {
        await propertyCheck(input: spans) { spans in
            let points = Set(merged(spans).joined())
            #expect(points == Set(spans.joined()))
        }
    }
}
```

| [INDEX] | [PROPERTY]   | [FORM]                                               | [ACCEPTS_ALONE]                     |
| :-----: | :----------- | :--------------------------------------------------- | :---------------------------------- |
|  [01]   | Invariant    | Output sorted, disjoint, or within its bound         | `[]` for every input                |
|  [02]   | Conservation | Same elements, points, or total before and after     | Input returned unchanged            |
|  [03]   | Inverse      | `parse(format(value)) == value`                      | One mistake both directions share   |
|  [04]   | Reference    | Slow plain algorithm or another package's answer     | Nothing, where its author differs   |
|  [05]   | Relation     | Reordered, scaled, or split input changes output so  | Mistakes independent of that change |
|  [06]   | Idempotence  | `normalized(normalized(value)) == normalized(value)` | Constant for every input            |

- Draws fit the rule they test: ranges from 0 to 30 overlap often, where ranges over all of `Int` never do and leave a merge untested
- `propertyCheck` takes up to ten generators and draws 100 inputs, which `count:` changes
- Failing inputs rerun the closure many times during shrinking, so it reads values alone and touches no file, clock, or shared state
- `#expect` and thrown errors both count as a failure of that input

## [02]-[GENERATORS]

Draws are uniform, so a range almost never yields its own limits, and `Gen.oneOf` or `Gen.frequency` gives each limit a share:

```swift
let count = Gen.oneOf(Gen.int(in: 0...1_000_000), Gen.always(0), Gen.always(1_000_000))
let pick = zip(Gen.int().array(of: 1...8), Gen.int(in: 0...7)).map { values, index in (values, index % values.count) }
```

| [INDEX] | [GENERATOR]                                             | [DRAWS]                        | [SHRINKS]                        |
| :-----: | :------------------------------------------------------ | :----------------------------- | :------------------------------- |
|  [01]   | `Gen.int(in:)`, `Gen.uint8(in:)`                        | Integer in range               | Toward zero or the nearest bound |
|  [02]   | `Gen.double(in:)`                                       | Finite value in range          | Toward zero or the nearest bound |
|  [03]   | `.array(of:)`, `.string(of:)`                           | Length in range, then elements | Shorter, then each element       |
|  [04]   | `.set(ofAtMost:)`, `.dictionary(ofAtMost:)`             | Elements with repeats dropped  | As an array                      |
|  [05]   | `.optional(valueRate:)`                                 | `nil` or a value               | Value, then `nil`                |
|  [06]   | `zip(...)`                                              | Independent values as a tuple  | One value at a time              |
|  [07]   | `Gen.oneOf(...)`, `Gen.frequency((2, a), (1, b))`       | Value of one generator         | Inside the generator drawn       |
|  [08]   | `Gen<Suit>.case`, `Gen.element(of:)`, `Gen.always(...)` | Case, optional element, value  | Nothing                          |

- Draws depending on another draw are taken together and joined in `map`, as generators have no `flatMap`
- Valid values are built in `map` (`$0...($0 + $1)`), where `.filter` on rare values ends in a run limit error naming `.maximumAttempts(n)`
- `Gen.element(of:)` yields `nil` for an empty collection, so `.compactMap { $0 }` unwraps it
- Text takes generators of the classes its code treats apart: empty, combining marks, a line end, and a digit of another script
- Generators of a type shared by suites are `static let` members of one `enum`, beside the type's doubles

## [03]-[MODELS]

Stateful types are checked against a plain value under a random sequence of operations, each operation a case and each answer compared:

```swift
enum Step: Sendable { case push(Int), pop }

@Test func ringMatchesAnArray() async {
    let steps = Gen.frequency((2, Gen.int(in: 0...9).map(Step.push)), (1, Gen.always(Step.pop))).array(of: 0...40)
    await propertyCheck(input: steps) { steps in
        let states = steps.reductions((ring: Ring<Int>(capacity: 3), model: [Int]())) { state, step in
            switch step {
            case .push(let value): (state.ring.pushing(value), Array((state.model + [value]).suffix(3)))
            case .pop: (state.ring.popped().rest, Array(state.model.dropFirst()))
            }
        }
        #expect(states.map(\.ring.elements) == states.map(\.model))
        #expect(states.map { $0.ring.popped().first } == states.map(\.model.first))
    }
}
```

- Capacity 3 against up to 40 steps fills and drops an element in most draws, where a capacity of 1,000 never fills
- Weights keep a container from draining, and a failing sequence shrinks to the few steps that matter
- Models hold the rule in its plainest form, as a model sharing the tested data structure shares its faults
- Asynchronous types take the same steps on a task executor the test runs, with a step releasing each held reply

## [04]-[REPLAY]

Failures print `Failure occured with input X` beside a line `.fixedSeed("<seed>")`, and that input leaves as a row:
1. Add the printed `.fixedSeed("<seed>")` to the `@Test`, which then draws that input alone
2. Read the shrunk input, which is small and not always smallest, as shrinking stops at a local minimum
3. Write the input as a case of an ordinary `@Test(arguments:)`, and fix the code against it
4. Remove `.fixedSeed`, as a seed left on a passing test records an issue
5. Widen the generator's share of that input's class where 100 draws had missed it before

Code drawing its own random numbers takes `using generator: inout some RandomNumberGenerator`, and a property check draws its seed:

```swift
@Test func delaysStayUnderTheirCap() async {
    let seed = zip(Gen.uint64(), Gen.uint64(), Gen.uint64(), Gen.uint64()).withoutShrink()
    await propertyCheck(input: seed) { seed in
        var generator = Xoshiro(seed: seed)
        let delays = delays(count: 6, using: &generator)
        #expect(zip(delays, 0...).filter { $0 > .milliseconds(100 << $1) }.map(\.0) == [])
    }
}
```

- `Xoshiro` passes its seed on unmixed, so `(1, 0, 0, 0)` draws the lower bound of a range many times over, and a wrong cap passes
- Checks over seeded output state a bound or a distribution, as an exact sequence pins one generator's algorithm
