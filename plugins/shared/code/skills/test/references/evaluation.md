# [EVALUATION]

Judging reads what tests detect and what their support, infrastructure, and layout cost, and leaves every file as found. Each finding holds its place (`<path>:<line>`), kind, verdict, and the source or break behind it.

## [01]-[ORDER]

Existing suites are judged against their code's source, as a suite read first sets its own case list as the standard:
1. Run: whole suite, then again in shuffled order, each red or varying test settled before any verdict rests on it
2. Order: modules by worth, so verdicts reach costly behavior first
3. Support: shared code and infrastructure read whole before any suite, as a faulty helper decides every test standing on it
4. Cases: list one module's behaviors and partitions from its source and interface before opening its tests
5. Place: read each test to its assertion and set it beside the behavior, partition, and source of its expected value, or beside none
6. Break: apply one break per listed partition and record which tests turn red
7. Verdict: give each test one verdict from the table, first matching row deciding

| [INDEX] | [FINDING]                                                              | [VERDICT] |
| :-----: | :--------------------------------------------------------------------- | :-------- |
|  [01]   | No decision behind it: echo, change detector, dependency, type         | Delete    |
|  [02]   | Expected value comes from code or a run, and its behavior has a source | Replace   |
|  [03]   | Expected value comes from a run, and its behavior has no source        | Label     |
|  [04]   | No break at the partition it claims turns it red                       | Replace   |
|  [05]   | Another test holds its partition and turns red on the same breaks      | Merge     |
|  [06]   | Independent value, with a faulty assertion, setup, scope, or input     | Rebuild   |
|  [07]   | Partition from its source, independent value, red on its break         | Keep      |

- Parser-based lint finds assertion-free bodies, conditional assertions, self-comparisons, focused or skipped tests, and fixed waits before any read
- Verdicts follow evidence on that test, as age, length, or an ugly form says nothing of what it detects
- Tests of one behavior at different scopes stay when each catches a break the other misses (a rule in a unit, its connection in a journey)
- Tests this machine cannot run are judged by reading, each verdict naming the production change they must turn red for

## [02]-[CONTENT]

Most junk passes on every run, so it is found by its sign:

| [INDEX] | [KIND]          | [SIGN]                                                                                                    | [VERDICT] |
| :-----: | :-------------- | :-------------------------------------------------------------------------------------------------------- | :-------- |
|  [01]   | Tautological    | Expected value from code's own formula, helper, or sibling member, a result's own fields, or a run        | Replace   |
|  [02]   | Shared source   | Expected value asked of the same vendor call, tool, or engine that code under test asks                   | Replace   |
|  [03]   | Closed loop     | Input written by the subject's own encoder, or output read by its own decoder, with no outside bytes      | Replace   |
|  [04]   | Unlabelled pin  | Value or limit recorded from a run and presented as specification                                         | Replace   |
|  [05]   | Vacuous         | No assertion runs: empty loop, uncalled callback, unawaited promise, branch, swallowed error, reused name | Replace   |
|  [06]   | Weak            | Non-null, truthy, type, length, substring, no error, or a wide range, which many wrong outputs satisfy    | Rebuild   |
|  [07]   | Collapsed       | Values joined into one boolean, count, or flag object before assertion, a wrong set of equal size passing | Rebuild   |
|  [08]   | Blind negative  | Any rejection passes, or predicate is false whether or not code is correct                                | Rebuild   |
|  [09]   | Refusal-only    | Every outcome a suite asserts is an error, and code refusing everything passes                            | Rebuild   |
|  [10]   | Overclaiming    | Name or comment states a law, limit, or number that no assertion checks                                   | Rebuild   |
|  [11]   | Abstaining      | Answer of unknown, unsupported, or not comparable counts as a match                                       | Rebuild   |
|  [12]   | Unreached       | Setup never routes into the case a test's name claims                                                     | Rebuild   |
|  [13]   | Tour            | One body calls member after member under a title joined by "and", first red hiding the rest               | Rebuild   |
|  [14]   | Echo            | Asserted value is one a stub was told to return, with no work by code under test in between               | Delete    |
|  [15]   | Self-tested     | Asserts a fact of its own fixture, case list, or helper                                                   | Delete    |
|  [16]   | Change detector | Red only when a decision changes on purpose: constant, version pin, configuration text, exact wording     | Delete    |
|  [17]   | Dependency      | Fact of a package, or presence of a local patch to it, with no decision of own code on top                | Delete    |
|  [18]   | Type-proven     | Fact a compiler proves: a type, an error class, an export's existence, a removed symbol's absence         | Delete    |
|  [19]   | Ignored         | Skipped or excluded test no run executes                                                                  | Rebuild   |
|  [20]   | Duplicate       | Red for the same breaks as another test                                                                   | Merge     |
|  [21]   | Coupled         | Red after a correct rewrite, with return values, reachable state, outside effects, and errors unchanged   | Rebuild   |
|  [22]   | Costly          | Real wait, wide scope, or repeated rounds where a smaller form shows the same behavior                    | Rebuild   |
|  [23]   | Flaky           | Verdict changes between runs of unchanged code, which teaches readers to disregard red                    | Rebuild   |

Values copied from code leave traces a reader finds with production open beside the test:
- Production constant, formatter, converter, or encoder called on the expected side
- Literals matching a production table row for row, or a branch repeating production's own
- Full floating-point precision under a small epsilon with no publication, tool, or hand calculation named
- Bound scaled by the constant it is meant to check, which moves with a wrong constant
- Oracle of another name running on the subject's own engine, a second library included once it wraps the first

## [03]-[SUPPORT]

Support code is judged by its readers and by what it hides from them:

| [INDEX] | [KIND]         | [SIGN]                                                                                         | [VERDICT] |
| :-----: | :------------- | :--------------------------------------------------------------------------------------------- | :-------- |
|  [01]   | Unread         | No suite reads it, or suites of its own are its sole readers                                   | Delete    |
|  [02]   | Oversized      | More logic than the code it helps test, or suites building the same resource by hand around it | Delete    |
|  [03]   | Second subject | Production's algorithm written again as an oracle of equal complexity                          | Delete    |
|  [04]   | Buried answer  | Expected value, threshold, or verdict sits in a helper, fixture, or file its case never names  | Inline    |
|  [05]   | Single reader  | Shared folder holds what one suite reads                                                       | Inline    |
|  [06]   | Borrowed       | Suite imports a member of a sibling suite                                                      | Move      |
|  [07]   | Copied         | Same builder, folder, server, or check written more than once, copies differing slightly       | Merge     |
|  [08]   | Mixed          | Description joins subjects by "and", or fixtures, benchmarks, and product tooling share a file | Split     |
|  [09]   | Moded          | Flag, mode, or bare boolean selects behavior, some modes run by the harness's own tests alone  | Split     |
|  [10]   | Lenient        | Callers repeat one more assertion around its result                                            | Rebuild   |
|  [11]   | Swallowing     | Any rejection becomes `false`, and a broken setup reads as the expected refusal                | Rebuild   |
|  [12]   | Circular       | Built on the production function its readers test                                              | Rebuild   |
|  [13]   | Impossible     | Fixture assigns fields production alone writes, reaching states no caller can                  | Rebuild   |
|  [14]   | Leaking        | Changes working folder, environment, or globals of the process running other tests             | Rebuild   |

Keep a domain assertion that performs action and assertion together when every condition holds:
- Distinguishing input and expected value are literal arguments at each call site
- One domain assertion serves one kind of expected outcome, with no boolean or mode parameter
- Failures are attributed to its calling test's line
- Failure output beats a generic assertion's: a diff, a named law, or its input
- Arguments that pass trivially are refused (one object given as each side of an equality check)

Remove a domain assertion that takes a flag, reads fixture fields in place of parameters, returns a boolean, or must be opened to learn which input ran.

## [04]-[INFRASTRUCTURE]

Hand-written infrastructure fails on its own account and hides what it skips. Each row takes the verdict Substitute, with its owner named:

| [INDEX] | [HAND_WRITTEN]  | [SIGN]                                                                 | [OWNER]                                      |
| :-----: | :-------------- | :--------------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | Server          | Socket, listener, or request loop answering success to anything sent   | Service's container, emulator, or test mode  |
|  [02]   | Supervisor      | Spawn, watch, and kill code, port read from a log by pattern           | Runner's server fixture, process library     |
|  [03]   | Runner          | Own discovery, case loop, setup order, or timeout beside the runner's  | Runner's hooks, parameters, and limits       |
|  [04]   | Wait            | Sleep, yield, spin, or virtual time moved by an amount nothing states  | Event, gate, idle signal, fake clock         |
|  [05]   | Clock           | Own clock type beside a platform's or package's                        | Platform's or package's fake clock           |
|  [06]   | Temporary files | Folder made and deleted in a suite, or left in the source tree         | Runner's or platform's scoped folder         |
|  [07]   | Comparison      | Absolute difference per component, pixel loop, joined equalities       | Structural, approximate, or image comparison |
|  [08]   | Generator       | Own random sequence, shapes drawn by arithmetic on a seed              | Property library with its shrinker           |
|  [09]   | File format     | Writer or parser of a public format typed into a suite                 | Independent codec, file from another program |
|  [10]   | Tool internals  | Deep import of a tool's private files, in-memory copy of its file tree | Tool's command, or its published test double |
|  [11]   | Vendor surface  | Enumerations, attributes, or a protocol retyped from a vendor          | Vendor's declarations, recorded session      |

Fixtures and doubles show faults of their own:
- Case needing no engine waits for one -> Split, the engine's fixture kept to cases that reach it
- One interface faked more than once, fakes disagreeing on an edge -> Merge
- Fake unable to disagree with its caller (echoes every write, accepts every flag) -> Rebuild
- Script or string in a suite retyping a protocol another program writes -> Rebuild on the producer's own codec

## [05]-[PROBES]

Machines are legitimate subjects when a product's contract names the platform, the test creates the state it reads, and its expected value is written in the test. Probes let the machine supply the answer, and one commit then gives different verdicts on different machines:

| [INDEX] | [KIND]             | [SIGN]                                                                                      | [VERDICT] |
| :-----: | :----------------- | :------------------------------------------------------------------------------------------ | :-------- |
|  [01]   | Chosen answer      | Platform, architecture, feature query, or disk behavior selects an expected value or path   | Rebuild   |
|  [02]   | Computed answer    | Zone, locale, host name, processor count, path length, or default unit in an expected value | Rebuild   |
|  [03]   | Inventory          | Expected list, or the item picked from it, is whatever is installed, running, or open       | Rebuild   |
|  [04]   | Ambient user       | Login shell, dotfiles, real home, preferences, keychain, or an environment minus a list     | Rebuild   |
|  [05]   | Default rendering  | Installed font, keyboard layout, or display scale feeds layout, text, or pixels             | Rebuild   |
|  [06]   | Wall clock         | Real timestamps meet a time window in code, or elapsed time has an upper bound              | Rebuild   |
|  [07]   | Unmade condition   | Passes because something was never loaded, or a closed port is assumed to stay closed       | Rebuild   |
|  [08]   | Wide scan          | Processes, windows, or ports matched by name across the machine                             | Rebuild   |
|  [09]   | Open network       | Public host, registry, or download reached while tests run                                  | Rebuild   |
|  [10]   | Silent absence     | Early return, filtered case table, conditional compile, or unregistered suite, run green    | Rebuild   |
|  [11]   | Fallback           | Requested device is missing, and another takes its place                                    | Rebuild   |
|  [12]   | Switched assertion | Environment variable replaces or drops assertions                                           | Split     |
|  [13]   | Host fact          | Tool is present, processor count is at least one, uptime is finite                          | Delete    |

## [06]-[ARCHITECTURE]

Test trees are judged with the source tree beside them, as a reader goes from a module to its suite by path and name:

| [INDEX] | [KIND]          | [SIGN]                                                                                     | [VERDICT] |
| :-----: | :-------------- | :----------------------------------------------------------------------------------------- | :-------- |
|  [01]   | Joined          | File name joins subjects, or section dividers inside it name modules                       | Split     |
|  [02]   | Outgrown        | Top-level groups name different modules, or imports never touch the file's namesake        | Split     |
|  [03]   | Omnibus         | One file holds every rule, command, or plug-in of a family                                 | Split     |
|  [04]   | Scattered       | One module's cases spread over suites with no subject telling them apart                   | Merge     |
|  [05]   | Repeated        | Near-identical suite per member for a rule one shared owner decides                        | Merge     |
|  [06]   | Misfiled        | Cases call entry points of a module with a suite elsewhere                                 | Move      |
|  [07]   | Misnamed        | Name states history or mechanism (regression, legacy, issue number, helper), not a subject | Move      |
|  [08]   | Flat            | Product has folders by concept, and its suites sit in one folder                           | Move      |
|  [09]   | Overhosted      | Pure logic runs inside a licensed host, device, browser, or container suite                | Move      |
|  [10]   | Far fixture     | Data file sits away from its one reader                                                    | Move      |
|  [11]   | Unowned         | Folder named helpers, common, or utils with readers in unrelated suites                    | Split     |
|  [12]   | Repository rule | Suite of a package reads the live checkout's manifests, docs, or workflows                 | Move      |
|  [13]   | Tooling         | Runs under the test runner, writes an artifact, asserts nothing a user meets               | Move      |

Length alone is no defect: a long suite with one subject stays whole.

Modules and suites with no counterpart by name:

```bash
SOURCE=<source folder> TESTS=<test folder> MARK='<regex of suffixes one side adds to a module name>'
stems() { jq -Rr --arg mark "$MARK" 'split("/")[-1] | sub("\\.[^.]+$"; "") | gsub($mark; "") | ascii_downcase | gsub("[-_]"; "")' | sort -u; }
comm -3 <(git ls-files "$SOURCE" | stems) <(git ls-files "$TESTS" | stems)
```

- Left column names modules with no suite, each a gap once a break in it turns nothing red, as a caller's suite can hold its behavior
- Indented column names suites matching no module, each joined, misnamed, support, or left behind by a deleted module

## [07]-[FALSE_FINDINGS]

Signs open a question, and each form is right under its condition and junk without it:

| [INDEX] | [FORM]                                    | [RIGHT_WHEN]                                                                             |
| :-----: | :---------------------------------------- | :--------------------------------------------------------------------------------------- |
|  [01]   | Formula restated in a test                | Taken from its publication, or a naive algorithm beside one hand-worked case             |
|  [02]   | Call count or order asserted              | Work avoided, order, or one release is the promise (retry, cache, rollback)              |
|  [03]   | Hash or bytes pinned                      | Users hold files or keys written in that form                                            |
|  [04]   | Hand-written peer or bytes                | Sends what a real one will not on demand: split frames, overflow, corrupt or stale input |
|  [05]   | Fake executable on a sealed path          | Reproduces a version or failure an installed tool cannot                                 |
|  [06]   | Poll                                      | Awaited state emits no event, and a deadline bounds it                                   |
|  [07]   | Long sleep in a child process             | Timeout that ends it is the subject                                                      |
|  [08]   | Own runner entry point                    | Host must own the main thread, and execution returns to the runner                       |
|  [09]   | Machine-wide scan                         | Nothing left running is the assertion, matched by a folder or id the test made           |
|  [10]   | Device limit read at run time             | Read places a boundary input, and the verdict on each side is written in the test        |
|  [11]   | Expected value taken from measured output | Same test first checks that output's endpoints, symmetry, and order                      |
|  [12]   | Exact equality of floating-point values   | Inputs and operations are exact in their representation                                  |
