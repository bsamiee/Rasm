---
name: test
description: "Use when writing, fixing, pruning, or reviewing tests in any language or choosing what to test next, covering oracles, cases, doubles, suites, and fault injection"
---

# [CODE_TEST]

Tests are detectors: each answers whether one behavior is correct, turns red when it is wrong, and stays green when it is right, whatever happens to code structure. Reading an implementation and asserting what it does is the cheapest way to a passing test, and that test agrees with every fault in code it was copied from. Work starts at a behavior's source of truth, chooses what decides pass or fail before test code exists, and ends when each test was seen red for a named reason.

- Use `<language>:testing` for runners, harnesses, and assertion members
- Use `code:benchmark` for cost claims

[REFERENCES]:
- [01]-[GENERATED](references/generated.md): Tests with generated inputs (properties, models, fuzz targets)
- [02]-[BOUNDARIES](references/boundaries.md): Tests of code that calls a database, service, or third-party package, and every test double
- [03]-[OUTPUTS](references/outputs.md): Snapshots, characterization of code with no specification, and end-to-end journeys
- [04]-[EVALS](references/evals.md): Evals of components with a model inside

## [01]-[DETECTOR]

Passing tests prove only that they ran. Lines count as checked when some assertion would fail if their result changed. Each property below is lost in a way a reader can see:

| [INDEX] | [PROPERTY]  | [HOLDS_WHEN]                                     | [LOST_WHEN]                                                         |
| :-----: | :---------- | :----------------------------------------------- | :------------------------------------------------------------------ |
|  [01]   | Sensitivity | Wrong behavior turns test red                    | Expected value has no source outside code, or no assertion runs     |
|  [02]   | Specificity | Correct rewrite of internals leaves test green   | Test reads call order, private members, or incidental wording       |
|  [03]   | Signal      | Same code, same verdict, failure names its input | Verdict varies between runs, or failure hides which input broke     |
|  [04]   | Cost        | Test runs inside edit loop                       | Suite is skipped while editing, unrelated changes force a test edit |

Most junk passes on every run, so it is found by its sign:

| [INDEX] | [KIND]          | [SIGN]                                                                                                      | [ACTION] |
| :-----: | :-------------- | :---------------------------------------------------------------------------------------------------------- | :------- |
|  [01]   | Tautological    | Expected value from code's own formula, helper, or sibling member, a result's own fields, or a run          | Replace  |
|  [02]   | Unlabelled pin  | Value or limit recorded from a run and presented as specification                                           | Replace  |
|  [03]   | Vacuous         | No assertion runs: empty loop, uncalled callback, unawaited promise, branch, swallowed error, shadowed name | Replace  |
|  [04]   | Weak            | Non-null, truthy, type, length, substring, no error, or a wide range, which many wrong outputs satisfy      | Rebuild  |
|  [05]   | Blind negative  | Any rejection passes, or predicate is false whether or not code is correct                                  | Rebuild  |
|  [06]   | Abstaining      | Answer of unknown, unsupported, or not comparable counts as a match                                         | Rebuild  |
|  [07]   | Unreached       | Setup never routes into the case a test's name claims                                                       | Rebuild  |
|  [08]   | Tour            | One body calls member after member under a title joined by "and", first red hiding the rest                 | Rebuild  |
|  [09]   | Echo            | Asserted value is one a stub was told to return, with no work by code under test in between                 | Delete   |
|  [10]   | Change detector | Red only when a decision changes on purpose: constant, version pin, configuration text, exact wording       | Delete   |
|  [11]   | Dependency      | Fact of a package, or presence of a local patch to it, with no decision of own code on top                  | Delete   |
|  [12]   | Type-proven     | Fact a compiler proves: a type, an error class, an export's existence, a removed symbol's absence           | Delete   |
|  [13]   | Ignored         | Skipped or excluded test no run executes                                                                    | Rebuild  |
|  [14]   | Duplicate       | Red for the same breaks as another test                                                                     | Merge    |
|  [15]   | Coupled         | Red after a correct rewrite, with return values, reachable state, outside effects, and errors unchanged     | Rebuild  |
|  [16]   | Costly          | Real wait, wide scope, or repeated rounds where a smaller form shows the same behavior                      | Rebuild  |
|  [17]   | Flaky           | Verdict changes between runs of unchanged code, which teaches readers to disregard red                      | Rebuild  |

- Replace -> test deleted, its partition tested anew from its source, as an edited test keeps its author's case list and values
- Rebuild -> behavior and expected value kept where their source holds them, the faulty part written again
- Merge -> case joins the test with the stronger oracle at the lower scope
- Delete -> test goes with no successor, a behavior own code builds on that fact being tested through own interface

## [02]-[SEQUENCE]

Task decides where work enters:

| [INDEX] | [TASK]                      | [ENTRY]                                                             |
| :-----: | :-------------------------- | :------------------------------------------------------------------ |
|  [01]   | New behavior                | Steps in order, each test before its implementation                 |
|  [02]   | Bug fix                     | Test red on bug before any fix, kept afterward as guard             |
|  [03]   | Existing code, source known | Steps in order, red at step 8 from a break in production            |
|  [04]   | Existing code, no source    | Characterization before any change                                  |
|  [05]   | Red test                    | Cause explained from source before any edit                         |
|  [06]   | Flaky test                  | Uncontrolled input found and fixed where it enters                  |
|  [07]   | Next test not chosen        | Worth, then steps in order for the behavior it ranks first          |
|  [08]   | Existing suite              | Suites, every verdict applied                                       |
|  [09]   | Review or grade             | Suites through its verdicts, each returned unapplied with its break |
|  [10]   | Production refactor         | Refactoring                                                         |

1. Source: read specification, issue, documentation, worked example, or user's statement of behavior before reading or writing implementation
2. Contract: state each behavior as precondition, action, and postcondition at an interface callers use, and ask the user about undecided cases
3. Worth: test behavior that holds a decision, and skip code with none, facts a type checker proves, dependency internals, and covered behavior
4. Scope: choose the lowest scope where behavior is observable and keep every collaborator inside it real
5. Oracle: choose what decides pass or fail, strongest available, before test code exists
6. Cases: list partitions and boundaries from the source, one case per partition
7. Test: write one test and name the production change that turns it red, a test with none is rebuilt around observable behavior
8. Red: run it and read its failure, which must come from the missing or broken behavior it names
9. Green: write the least code that passes and leave the test as written
10. Next: return to step 7 with one more case, chosen from what the last cycle showed
11. Form: once cases share a shape, raise them to a table, property, or fixture

Scope is drawn around one behavior, at the point a caller can observe it, and can span more than one class or function. Use a double only where code meets something slow, nondeterministic, or outside its process. When one fault fails many tests, narrow scope to locate it and keep collaborators real.

Tests that pass before their implementation exists check behavior that was already there, or check nothing: rewrite them until they fail. When a test fails after step 9, decide from its source whether code or test is wrong, then fix code, or rewrite the test for a contract that changed on purpose. Expected values change only when their source changes.

Tests written in bulk before any code describe imagined behavior and lock in structure before anything was learned. Each test is a tracer bullet: its result shows where to aim the next one.

Repeated runs of a flaky test locate its uncontrolled input:
- Red when repeated alone -> input sits inside the test or code (clock, random source, iteration order, race)
- Red only beside other tests -> tests share a resource (port, path, environment, global, table)
- Red only on a loaded or slower machine -> a wait or deadline stands in for an event

## [03]-[WORTH]

Tests gather where they are easy to write (pure helpers, constants, formats), and faults where code decides, changes, and meets other programs. Next test goes where a wrong answer costs most and is noticed least:

| [INDEX] | [SIGNAL]    | [WORTH_MORE]                                                       | [WORTH_LESS]                              |
| :-----: | :---------- | :----------------------------------------------------------------- | :---------------------------------------- |
|  [01]   | Consequence | Lost data, wrong money, open access, wrong answer that looks right | Failure its caller meets at once          |
|  [02]   | Detection   | Nothing between code and user refuses a fault                      | Compiler, schema, or next step refuses it |
|  [03]   | History     | Repeated fixes, behavior changes no test turned red for            | Unchanged since its last fault            |
|  [04]   | Decisions   | Branches, limits, order, state, retries, parsing                   | Pass-through and field mapping            |
|  [05]   | Reach       | Many callers, or callers outside the repository                    | One caller with tests through it          |

1. Map: list behaviors each module decides from its entry points and source of truth, and mark each one no test asserts, modules with no suite first
2. History: rank files by fixes and by commits that changed no test
3. Read: open the silent commits of top files, as each that changed behavior names a decision nothing guards, and a refactor is rightly silent
4. Rank: order marked behaviors by the table, consequence and detection before the rest
5. Oracle: between equal behaviors take the one with a specification, a real peer, or a closed form
6. Next: rank again after each test, moving on once a behavior's partitions are held, as more cases inside one add cost alone

```bash
SINCE=<date> SOURCE=<source folder> TESTS='<regex of test paths>'
git log --since="$SINCE" --name-only --format='%x01%s' | jq -Rrs --arg source "$SOURCE/" --arg tests "$TESTS" --rawfile tracked <(git ls-files) '
  ($tracked | split("\n") | map({(.): true}) | add) as $live
  | split("\u0001")[1:]
  | map(split("\n") | map(select(. != "")) | {fix: (.[0] | test("\\bfix"; "i")), silent: (.[1:] | any(test($tests)) | not), file: .[1:][]})
  | map(select((.file | startswith($source)) and (.file | test($tests) | not) and $live[.file]))
  | group_by(.file)
  | map({file: .[0].file, fixes: (map(select(.fix)) | length), silent: (map(select(.silent)) | length), commits: length})
  | sort_by(-.fixes, -.silent)[]
  | [.fixes, .silent, .commits, .file] | @tsv'
```

Columns read fixes, commits with no test changed, all commits, and path. Commits spanning much of a tree count for every file in them and say little of one.

Behavior skipped as hard to test names what its code needs:
- Decision mixed with an effect -> decision split out as a function over values, the effect run once against its real dependency
- Collaborator outside the process -> real engine, or scripted peer on loopback
- Outcome no interface exposes -> signal its callers need as well (status, event, returned value), added to the interface
- Construction needing many objects -> parts the behavior reads passed in as parameters

## [04]-[ORACLE]

Oracles decide pass or fail. Left unchosen, an oracle defaults to what code returned when run, which can only confirm. Use the strongest row available:

| [INDEX] | [ORACLE]        | [FORM]                                                                               |
| :-----: | :-------------- | :----------------------------------------------------------------------------------- |
|  [01]   | Specified value | Literal or closed form from specification or hand calculation                        |
|  [02]   | Real peer       | Program code must agree with (shell, engine, server, compiler) run on the same input |
|  [03]   | Reference       | Trusted implementation by a different, simpler algorithm                             |
|  [04]   | Property        | Fact every correct output has                                                        |
|  [05]   | Relation        | Fact linking outputs of related inputs                                               |
|  [06]   | Approved output | Output a person read against its input and approved                                  |
|  [07]   | No crash        | Absence of failure, when no other row applies                                        |

- Write expected values in a form unlike the computation under test: a literal in another notation, a hand-worked value, a specification vector
- Write each expected value before the first run, as one typed after a run printed it is a pin under any label
- Settle a first run that disagrees from the source before touching either side, as that disagreement is what the test exists to find
- Give inputs distinct, non-default, asymmetric values, a reused, swapped, reversed, or echoed input then changes the result
- Take one side of each comparison from outside the library under test, as its inverse, distance, or parser shares its misreadings
- Derive tolerances and limits from a stated precision, a representation's step, or input size, as a bound widened until green fits faults too
- Run a peer in the test or record its answers by a script kept beside them, with a row per version where versions differ
- Give unknown and refused answers expected values of their own, as a comparison skipping them passes code that always abstains
- Test an algorithm's cost by counting work (comparisons, allocations, calls) against the bound it gives, at sizes that separate growth orders
- With no specified value, take a weaker independent row before recorded output

## [05]-[CASES]

Happy path is one partition. Faults sit at limits, empty inputs, and error paths:

| [INDEX] | [FORM]                                                                | [SIGN_OF_FAILURE]                                      |
| :-----: | :-------------------------------------------------------------------- | :----------------------------------------------------- |
|  [01]   | Each case names its partition                                         | Cases differ in incidental values alone                |
|  [02]   | Cases on each side of every documented limit                          | Cases mid-partition, or one side of a limit            |
|  [03]   | Zero, one, and many, each form of empty its own case                  | One "empty" case for null, empty, missing, and blank   |
|  [04]   | Each sub-condition decides one case's outcome alone                   | Compound condition met by all-true and all-false cases |
|  [05]   | Negative case names its rejection: error kind, message key, or branch | Deleting its guard leaves test green                   |
|  [06]   | New code path adds rows to its behavior's table                       | Optimization merged with no row routed through it      |
|  [07]   | Setup asserts it reached its partition                                | Empty result equals empty expectation                  |

Assert message text only when code under test owns it and users read it.

## [06]-[TESTS]

Each test reads as a specification of one behavior: arrange, act once, assert, with its distinguishing input, action, and expected outcome visible in its body:

| [INDEX] | [FORM]                                                    | [SIGN_OF_FAILURE]                                              |
| :-----: | :-------------------------------------------------------- | :------------------------------------------------------------- |
|  [01]   | Name states behavior and condition                        | Name states mechanism, a package, an issue number, a counter   |
|  [02]   | One behavior, as many assertions as it needs              | Failure leaves open which behavior or input broke              |
|  [03]   | Assertions and read-back through an interface callers use | Direct store query, production member only tests call          |
|  [04]   | Whole result compared once                                | Fields picked one by one, rest free to be wrong                |
|  [05]   | Case name or fixture path names an outside value's source | Literal no reader can trace                                    |
|  [06]   | Failure prints input from case data, then got and want    | Row index, hand-typed label, `expected true`                   |
|  [07]   | Logic enumerates inputs or derives cases from an oracle   | Loop or branch recomputes expected value or picks an assertion |
|  [08]   | Clock, random source, locale, zone, order, network fixed  | Retry, raised threshold, or skip added after a flaky run       |
|  [09]   | Unordered results compared as sets or sorted              | Assertion on iteration order no contract states                |
|  [10]   | Fake blocks until released, test waits for idle tasks     | Sleep or poll loop deciding task order                         |
|  [11]   | Added test raises runner's test count                     | Count unchanged, "not applicable" reported as a pass           |
|  [12]   | Short arrangement                                         | Long arrangement from a wide scope or a missing builder        |

Assert on internals only for a property no interface exposes, in a separate file that states why. Waiting for idle tasks lets a test assert absence exactly, which a poll with a timeout cannot.

## [07]-[STRUCTURE]

Remove repetition by raising the form of a test, in table order. State mechanics once and keep every case written out with its data visible. A helper extracted to shorten a test leaves its repetition in place and moves input or expected value out of sight:

| [INDEX] | [REPETITION]                   | [FORM]                                     | [CONDITION]                         |
| :-----: | :----------------------------- | :----------------------------------------- | :---------------------------------- |
|  [01]   | Tests alike except for data    | Table or parameterized test                | Rows share action and assertion     |
|  [02]   | Rows following a rule          | Property                                   | One sentence states its rule        |
|  [03]   | Construction of valid objects  | Builder with defaults                      | No default decides an outcome       |
|  [04]   | Environment setup              | Runner's fixture, lifecycle, or fake clock | Fixture returns a value             |
|  [05]   | Assertion lines on one concept | Domain assertion or matcher                | Message names concept or law broken |

- Split cases that differ in kind into separate tables or tests, a mode column turns into branches inside the loop
- Read the installed runner's docs and use its parametrization, subtests, fixtures, diff matchers, and traces before writing assertions
- Start builder defaults empty and let each test opt in to what decides its result

Files follow the code they test:
- One suite covers one module, at that module's path in the test tree and under its name
- Suites bundling modules under a joined name split by module, which shows each module's missing cases
- Suites outgrowing one read split by concepts their module exposes, independent subjects (rules, commands) taking a case file each
- Shared support modules hold construction and harness alone, with expected values staying in their tests

Keep a domain assertion that performs action and assertion together when every condition holds:
- Distinguishing input and expected value are literal arguments at each call site
- One domain assertion serves one kind of expected outcome, with no boolean or mode parameter
- Failures are attributed to its calling test's line
- Failure output beats a generic assertion's: a diff, a named law, or its input
- Arguments that pass trivially are refused (one object given as each side of an equality check)

Remove a domain assertion that takes a flag, reads fixture fields in place of parameters, returns a boolean, or must be opened to learn which input ran.

## [08]-[BREAKS]

Breaks show what a test detects: one deliberate fault in production code, and an assertion that turns red for it. Tests of existing code, tests never seen red, and oracles relaxed against a false positive each take one:
1. Name: state a fault the source rules out before running anything (`>` for `>=`, wrong branch, dropped effect, swapped arguments, removed guard)
2. Apply: edit production code, or revert a bug's fix with its tests kept, as an imagined break proves nothing
3. Read: run tests claiming that behavior and read each failure, as red counts from an assertion on behavior alone, never a compile or setup step
4. Restore: put code back from a copy taken before the break, as a checkout from version control drops uncommitted edits

Files other sessions build or read take their breaks in a separate worktree.

Mutation tools generate breaks where a language has one, and their survivors are read one by one:
- Survivor at a limit or branch its source states -> case on each side of that limit, asserted at an interface
- Survivor changing no observable result -> equivalent code, left or simplified in production
- Survivor in code no source explains -> behavior put to the user, or code deleted
- Survivors killed by asserting a line's internals turn into coupled tests, and a score raised by them measures nothing

Breaks say nothing of a wrong expected value, as tests copied from faulty code catch breaks too, so expected values are checked against their source apart from breaks.

## [09]-[INDEPENDENCE]

Code and test written from one mental model share its mistakes. Each test needs one row below to be independent of its code's author, and rows 01 to 05 need no second agent:

| [INDEX] | [DIFFERENT]     | [OBTAINED_BY]                                                            |
| :-----: | :-------------- | :----------------------------------------------------------------------- |
|  [01]   | Source of truth | Cases and expected values fixed at steps 1 to 6                          |
|  [02]   | Time            | Test red before its implementation exists                                |
|  [03]   | Mechanism       | Generated inputs under a property, relation, or reference                |
|  [04]   | Mechanism       | Applied break as proof a test can fail                                   |
|  [05]   | Mechanism       | Comparison with a real peer, trusted implementation, or previous version |
|  [06]   | Author          | Contract below                                                           |

Delegating to another agent adds a different author only when the request is the contract below. Prompts written for the occasion carry their writer's reading of implementation, choice of cases, and expected values, and come back confirming them:

```xml
<request>{{REQUEST}}</request>
<behavior_source>
{{BEHAVIOR_SOURCE}}
</behavior_source>
<public_interface>
{{PUBLIC_INTERFACE}}
</public_interface>
<tests>{{TEST_PATH}}</tests>
<run>{{TEST_COMMAND}}</run>
<rules>
Sender wrote or read the implementation. Sender's expected values, case list, and reasoning are withheld on purpose: a verdict that shares them shares their mistakes.
Derive every behavior, case, and expected value from behavior_source. Where behavior_source leaves a case open, return it as unspecified and take no answer from code.
When request is author: write tests at tests through public_interface before opening any implementation file, then run them. Leave a test that fails against the implementation unchanged, leave the implementation unchanged, and return the disagreement.
When request is critique: read tests at tests. For each test, name one production change that must turn it red, apply it, run the test, and restore the code. Compare each expected value with behavior_source, never with what the code returns.
When run is sender: run nothing and return each break as an edit with the test it must turn red.
</rules>
<result>
Per test: name, behavior, source of its expected value, break, and its result under that break.
Then: behaviors in behavior_source with no test, unspecified cases, disagreements between tests and implementation.
</result>
```

- Send: fill slots and send the block whole to a fresh agent, adding no text outside slot values; a fork inherits its sender's conversation
- `{{REQUEST}}`: `author` or `critique`
- `{{BEHAVIOR_SOURCE}}`: specification text or paths, copied whole, with no paraphrase and no line derived from implementation
- `{{PUBLIC_INTERFACE}}`: signatures, commands, or endpoints, without bodies
- `{{TEST_PATH}}`: where tests are written or read
- `{{TEST_COMMAND}}`: their run command, or `sender` when the sending session runs suites and applies returned breaks
- Absent source: code with no source to copy has no independent author, and takes characterization
- Disagreement: a returned test red against implementation is settled from its source, an edit that turns it green discards its independence

## [10]-[SUITES]

Existing suites are judged against their code's source, as a suite read first sets its own case list as the standard:
1. Run: whole suite, then again in shuffled order, each red or varying test settled before any verdict rests on it
2. Order: modules by worth, so verdicts and new tests reach costly behavior first
3. Cases: list one module's behaviors and partitions from its source and interface before opening its tests
4. Place: read each test to its assertion and set it beside the behavior, partition, and source of its expected value, or beside none
5. Break: apply one break per listed partition and record which tests turn red
6. Verdict: give each test one verdict from the table, first matching row deciding
7. Apply: write replacements and merged rows, see each red on its break, then delete the old test
8. Remove: delete what a deleted test alone read (fixtures, snapshots, doubles, helpers, runner settings, packages)
9. Fill: write tests for partitions left with none, by worth

| [INDEX] | [FINDING]                                                              | [VERDICT] |
| :-----: | :--------------------------------------------------------------------- | :-------- |
|  [01]   | No decision behind it: echo, change detector, dependency, type         | Delete    |
|  [02]   | Expected value comes from code or a run, and its behavior has a source | Replace   |
|  [03]   | Expected value comes from a run, and its behavior has no source        | Label     |
|  [04]   | No break at the partition it claims turns it red                       | Replace   |
|  [05]   | Another test holds its partition and turns red on the same breaks      | Merge     |
|  [06]   | Independent value, with a faulty assertion, setup, scope, or input     | Rebuild   |
|  [07]   | Partition from its source, independent value, red on its break         | Keep      |

- Labelled tests carry characterization in their name until the user decides their behavior
- Kept tests stay as written, as restyling a sound test risks its detection for no gain
- Merges keep every partition the merged tests held, and the surviving test is the one with the stronger oracle
- Tests of one behavior at different scopes stay when each catches a break the other misses (a rule in a unit, its connection in a journey)
- Deletion follows evidence on that test, as age, length, or an ugly form says nothing of what it detects
- Suites end catching every earlier break that stood for a decision, at the same or lower run time
- Parser-based lint finds assertion-free bodies, conditional assertions, self-comparisons, focused or skipped tests, and fixed waits before any read

## [11]-[REFACTORING]

Each step changes either production code or tests, and the side left alone checks the side that changed:

| [INDEX] | [CHANGED]       | [FIXED]         | [PROOF]                                   |
| :-----: | :-------------- | :-------------- | :---------------------------------------- |
|  [01]   | Production code | Tests           | Covering tests green per step             |
|  [02]   | Tests           | Production code | Every break caught before is caught after |

- Before a first production edit, apply breaks to code about to change and add a test for each break nothing catches
- Tests red under a behavior-preserving change show changed behavior or coupling, rewrite a coupled test at an interface in its own step
- When an interface changes on purpose, rewrite its tests for the new shape in a separate step
- Tests rewritten under fixed code keep every partition and independent expected value they held
- Comparison proves only the breaks that were tried, choose breaks at each limit and branch a test names
- Use `code:rebuild` for production rebuilds
