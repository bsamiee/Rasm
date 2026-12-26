---
name: test
description: "Use when designing, reviewing, or rebuilding tests and their infrastructure, covering independent expectations, cases, fixtures, suite layout, and deliberate fault studies"
---

# [CODE_TEST]

Tests detect incorrect behavior through an interface callers use. Start with the source of expected behavior and choose what decides pass or fail before writing assertions. A test copied from the implementation shares its mistakes. The task and project rules determine when to edit tests. The execution owner runs the suites for the combined change.

- Use `<language>:testing` for runners, harnesses, and assertion members
- Use `code:benchmark` for cost claims

[REFERENCES]:
- [01]-[EVALUATION](references/evaluation.md): Judging existing tests, support code, infrastructure, and test tree layout
- [02]-[REBUILDING](references/rebuilding.md): Acting on verdicts, and refactoring tests or code they cover
- [03]-[GENERATED](references/generated.md): Tests with generated inputs (properties, models, fuzz targets)
- [04]-[BOUNDARIES](references/boundaries.md): Tests of code that calls a database, service, or third-party package, and every test double
- [05]-[OUTPUTS](references/outputs.md): Snapshots, characterization, end-to-end journeys, and evals of components with a model inside

## [01]-[DETECTOR]

Passing results cover only the cases that ran and the outcomes their assertions distinguish.

| [INDEX] | [PROPERTY]  | [HOLDS_WHEN]                                     | [LOST_WHEN]                                                         |
| :-----: | :---------- | :----------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | Sensitivity | Wrong behavior turns test red                    | Expected value has no source outside code, or no assertion runs     |
|  [02]   | Specificity | Correct rewrite of internals leaves test green   | Test reads call order, private members, or incidental wording       |
|  [03]   | Signal      | Same code, same verdict, failure names its input | Verdict varies between runs, or failure hides which input broke     |
|  [04]   | Cost        | Setup and run cost fit the behavior at stake     | Setup dominates, or unrelated changes force a test edit            |

## [02]-[TASK]

| [INDEX] | [TASK]                      | [ENTRY]                                                    |
| :-----: | :-------------------------- | :--------------------------------------------------------- |
|  [01]   | New behavior                | Derive expectations from the intended contract             |
|  [02]   | Bug fix                     | Use a case that distinguishes the bug from the correct result |
|  [03]   | Existing code, source known | Derive expectations independently of production code       |
|  [04]   | Existing code, no source    | Characterize behavior where a change needs a baseline      |
|  [05]   | Red test                    | Cause explained from source before any edit                |
|  [06]   | Flaky test                  | Uncontrolled input found and fixed where it enters         |
|  [07]   | Next test not chosen        | Find consequential failures that existing tests would miss |

Use the smallest scope where a caller can observe the behavior. Keep collaborators real within that scope. Substitute a peer at a slow, nondeterministic, or external boundary when the behavior under study permits it.

Distinguish compilation and setup from case selection, execution, and the assertion that observed the outcome. A failure establishes sensitivity to a fault when that fault reached the assertion and caused the failure. Resolve disagreements against the source of the contract.

For intermittent failures, use the circumstances to guide diagnosis. A failure in isolation can involve time, randomness, or a race. A failure beside other tests suggests shared resources. Under load, look for deadlines standing in for events. Trace the uncontrolled input before changing the test.

## [03]-[WORTH]

Prioritize decisions where a wrong result would be costly and hard to notice.

| [INDEX] | [SIGNAL]    | [WORTH_MORE]                                                       | [WORTH_LESS]                              |
| :-----: | :---------- | :----------------------------------------------------------------- | :---------------------------------------- |
|  [01]   | Consequence | Lost data, wrong money, open access, wrong answer that looks right | Failure its caller meets at once          |
|  [02]   | Detection   | Nothing between code and user refuses a fault                      | Compiler, schema, or next step refuses it |
|  [03]   | History     | Repeated fixes, behavior changes no test turned red for            | Unchanged since its last fault            |
|  [04]   | Decisions   | Branches, limits, order, state, retries, parsing                   | Pass-through and field mapping            |
|  [05]   | Reach       | Many callers, or callers outside the repository                    | One caller with tests through it          |

Trace a consequential decision from a public entry point to the assertions that would detect a wrong result. Use past fixes to find plausible faults. A change that touched no tests can still be covered by existing assertions.

When a behavior is difficult to observe, trace the difficulty to its cause.
- Decision mixed with an effect -> separate the pure decision from the boundary that performs the effect
- Collaborator outside the process -> real engine, or scripted peer on loopback
- Outcome no interface exposes -> signal its callers need as well (status, event, returned value), added to the interface
- Construction needing many objects -> parts the behavior reads passed in as parameters

## [04]-[ORACLE]

Choose an oracle that distinguishes the required result from a plausible fault. Use independent evidence for each claim.

| [INDEX] | [ORACLE]        | [FORM]                                                                               |
| :-----: | :-------------- | :----------------------------------------------------------------------------------- |
|  [01]   | Specified value | Literal or closed form from specification or hand calculation                        |
|  [02]   | Real peer       | Program code must agree with (shell, engine, server, compiler) run on the same input |
|  [03]   | Reference       | Trusted implementation by a different, simpler algorithm                             |
|  [04]   | Property        | Fact every correct output has                                                        |
|  [05]   | Relation        | Fact linking outputs of related inputs                                               |
|  [06]   | Approved output | Output a person read against its input and approved                                  |
|  [07]   | No crash        | Absence of failure when survival itself is the specified property                    |

- Derive expected values from a specification, a worked example, or a trusted reference. Recorded output establishes a baseline
- Choose distinct, asymmetric inputs that expose swapped, reversed, repeated, or echoed values
- Derive relations from the contract. For wire compatibility, use an external example to expose errors shared by both halves of a round trip
- Derive tolerances and limits from stated precision, representation, or input size. Revisit the derivation when the precision requirement changes
- Compare a peer on the same inputs and settings. Keep the source and relevant version with recorded answers
- Give unknown and refused answers expected values of their own, as a comparison skipping them passes code that always abstains
- Test an algorithm's cost by counting work (comparisons, calls) against the bound it gives, on input where a worse growth order breaks it
- With no specified value, take a weaker independent row before recorded output

## [05]-[CASES]

Choose cases that distinguish different required outcomes. At a documented saturation point, compare values on either side with the specified result. At a per-call work limit, make the first item beyond the limit change the expected result. A constant result there can hide dropped input.

| [INDEX] | [FORM]                                                                | [SIGN_OF_FAILURE]                                      |
| :-----: | :-------------------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Each case names its partition                                         | Cases differ in incidental values alone                |
|  [02]   | Cases on each side of every documented limit                          | Cases mid-partition, or one side of a limit            |
|  [03]   | Zero, one, and many, each form of empty its own case                  | One "empty" case for null, empty, missing, and blank   |
|  [04]   | Each sub-condition decides one case's outcome alone                   | Compound condition met by all-true and all-false cases |
|  [05]   | Negative case names its rejection: error kind, message key, or branch | Deleting its guard leaves test green                   |
|  [06]   | Distinct supported paths exercise the same public contract            | All cases exercise only the default path              |
|  [07]   | Setup asserts it reached its partition (change made before rollback)  | Empty result equals empty expectation                  |
|  [08]   | Silence has a control: one changed input, and the event is seen       | Nothing happened, and nothing could have               |
|  [09]   | Each distinct failure outcome follows from a reachable input or effect | Failure case has no connection to the public outcome   |
|  [10]   | Option left out has a row of its own                                  | Every row states the option, its default never read    |

Assert message text only when code under test owns it and users read it.

## [06]-[TESTS]

Show the distinguishing input, action, and expected outcome together. For stateful behavior, include the sequence of actions that creates the state.

| [INDEX] | [FORM]                                                    | [SIGN_OF_FAILURE]                                              |
| :-----: | :-------------------------------------------------------- | :------------------------------------------------------------- |
|  [01]   | Name states behavior and condition                        | Name states mechanism, a package, an issue number, a counter   |
|  [02]   | One behavior, as many assertions as it needs              | Failure leaves open which behavior or input broke              |
|  [03]   | Read-back through a caller's interface or a second client | Production member only tests call, private field               |
|  [04]   | Compare the complete promised result                      | Relevant fields omitted or incidental details asserted         |
|  [05]   | Case name or fixture path names an outside value's source | Literal no reader can trace                                    |
|  [06]   | Failure prints input from case data, then got and want    | Row index, hand-typed label, `expected true`                   |
|  [07]   | Logic enumerates inputs or derives cases from an oracle   | Loop or branch recomputes expected value or picks an assertion |
|  [08]   | Clock, random source, locale, zone, order, network fixed  | Retry, raised threshold, or skip added after a flaky run       |
|  [09]   | Compare unordered results with their required multiplicity | Set comparison hides lost or duplicated entries                |
|  [10]   | Fake blocks until released, test waits for idle tasks     | Sleep or poll loop deciding task order                         |
|  [11]   | Selected case ran and reached its assertion                | Discovery, skip, or empty selection reported as a pass        |
|  [12]   | Setup names only what decides its result                  | Reader cannot tell which setup an outcome depends on           |

Isolate assertions about required internal properties that callers cannot observe. For an absent event, wait until all producers have completed and show that the same observer receives the event under a triggering input.

## [07]-[STRUCTURE]

Keep case data and independent expectations visible. Use the runner's tables, fixtures, subtests, and matchers when cases share the same action and assertion. Separate cases that require different test logic.

Group tests where callers look for the behavior. Keep shared construction and harness code separate from expected results. Backends implementing one contract can share its cases.

## [08]-[BREAKS]

For work that explicitly calls for deliberate faults, the execution owner chooses a fault the public contract rules out and applies it where the run cannot affect concurrent edits or builds. A result counts when the intended behavior assertion fails. Keep transient mutations out of the delivered source.

When the task uses a mutation tool, interpret surviving mutations against the contract.
- Survivor at a limit or branch its source states -> case on each side of that limit, asserted at an interface
- Survivor with no observed difference -> distinguish a missed path or weak assertion from a change that is equivalent for every permitted input
- Survivor in code no source explains -> determine whether a caller relies on the behavior before proposing its removal
- Survivors killed by asserting a line's internals turn into coupled tests, and a score raised by them measures nothing

Deliberate faults can expose weak assertions. Expected values still need an independent source.

## [09]-[INDEPENDENCE]

For independent authorship or review, give the reader the goal, behavior source, public interface, and relevant test paths. Let them derive cases and expected values before sharing a proposed answer. Leave unspecified cases open for the contract owner. Where no source specifies an existing result, label a recorded result as characterization.
