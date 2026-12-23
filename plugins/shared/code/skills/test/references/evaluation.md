# [EVALUATION]

Judging reads what tests detect and what their support, infrastructure, and layout hide, and leaves every file as found. Each finding holds its place (`<path>:<line>`), kind, verdict, and the source or break behind it.

## [01]-[ORDER]

Existing suites are judged against their code's source, as a suite read first sets its own case list as the standard:
1. Run: whole suite, then again in shuffled order, each red or varying test settled before any verdict rests on it
2. Order: modules by worth, so verdicts reach costly behavior first
3. Support: shared code and infrastructure read whole before any suite, as a faulty helper decides every test standing on it
4. Cases: list one module's behaviors and partitions from its source and interface before opening its tests
5. Place: read each test to its assertion and set it beside the behavior, partition, and source of its expected value, or beside none
6. Break: apply one break per listed partition and record which tests turn red
7. Verdict: give each test the first verdict below that fits

Verdicts on a test rest on where its expected value comes from, then on what it detects:
- Delete -> no decision of own code stands behind it
- Ask -> expected value comes from a run and no source states the behavior, so the user decides it
- Replace -> expected value comes from code, a run, or nowhere, and a source states the behavior
- Merge -> another test holds its partition and turns red on the same breaks
- Rebuild -> expected value is independent, and its assertion, setup, scope, or input is faulty
- Keep -> expected value is independent, and a break at its partition turns it red

Support, infrastructure, and layout take Delete, Merge, and Rebuild in the same sense, and 3 more:
- Replace -> runner, platform, package, or real peer already gives what was written by hand
- Move -> content is right and its place or name is wrong
- Split -> one file or fixture holds unrelated subjects

Evidence decides between verdicts:
- Assertions are judged over titles, as a test named for a package or a patch can check own behavior through own interface
- Tests of one behavior at different scopes stay when each catches a break the other misses (a rule in a unit, its connection in a journey)
- Tests this machine cannot run are judged by reading, each verdict naming the production change they must turn red for
- Parser-based lint finds assertion-free bodies, conditional assertions, self-comparisons, focused or skipped tests, and fixed waits before any read

## [02]-[CONTENT]

Most junk passes on every run, so it is found by its sign.

Delete:

| [INDEX] | [KIND]          | [SIGN]                                                                                                      |
| :-----: | :-------------- | :---------------------------------------------------------------------------------------------------------- |
|  [01]   | Echo            | Asserted value is one a stub was told to return, with no work by code under test in between                 |
|  [02]   | Self-tested     | Asserts a fact of its own fixture, case list, or helper                                                     |
|  [03]   | Change detector | Red only when a decision changes on purpose: constant, version pin, configuration text, exact wording       |
|  [04]   | Dependency      | Fact of a package, or presence of a local patch to it, with no decision of own code on top                  |
|  [05]   | Type-proven     | Fact a compiler or any running machine guarantees: a type, an export, a removed symbol, a processor present |

Replace:

| [INDEX] | [KIND]         | [SIGN]                                                                                                       |
| :-----: | :------------- | :----------------------------------------------------------------------------------------------------------- |
|  [01]   | Tautological   | Expected side calls production (formula, helper, constant, formatter) or reads a field of the result         |
|  [02]   | Closed loop    | One library, tool, or engine stands on each side: encoder and decoder, signer and verifier, same vendor call |
|  [03]   | Unlabelled pin | Value, limit, or accepted range recorded from a run and presented as specification                           |
|  [04]   | Vacuous        | No assertion runs: empty loop, uncalled callback, unawaited promise, swallowed error, expectation left out   |

Rebuild:

| [INDEX] | [KIND]         | [SIGN]                                                                                                             |
| :-----: | :------------- | :----------------------------------------------------------------------------------------------------------------- |
|  [01]   | Weak           | Wrong outputs pass: non-null, type or case tag, substring, either of 2 outcomes, tolerance coarser than its source |
|  [02]   | One-sided      | Values asserted to differ with no pair asserted equal, or ordered by a comparison equality satisfies               |
|  [03]   | Blind negative | Any rejection passes, a message pattern fits most messages, or one exact value is absent and its variants pass     |
|  [04]   | Collapsed      | Failure hides its cause: comparisons joined before assertion, count filtered in a query, exit status alone         |
|  [05]   | Refusal-only   | Every outcome a suite asserts is an error, and code refusing everything passes                                     |
|  [06]   | Overclaiming   | Name states a law, limit, "all", or "every" that no assertion, enumeration, or fresh seed covers                   |
|  [07]   | Abstaining     | Unknown, unsupported, missing, or failed reading counts as a match, or as the best score                           |
|  [08]   | Unreached      | Setup never routes into the case a name claims, or silence is read before its event could arrive                   |
|  [09]   | Tour           | One step reads no state an earlier step made, or an input is set back by hand before the next                      |
|  [10]   | Branched       | Table value or flag picks the action or assertion in a shared body                                                 |
|  [11]   | Coupled        | Red after a correct rewrite: private member, own module mocked by path, generated program matched as text          |
|  [12]   | Costly         | Real wait, wide scope, or repeated rounds where a narrower form shows the same behavior                            |
|  [13]   | Ignored        | Skipped or excluded test no run executes                                                                           |
|  [14]   | Flaky          | Verdict changes between runs of unchanged code, which teaches readers to disregard red                             |

Values copied from code with no call to it leave traces, read with production open beside the test:
- Literals match a production table row for row, or a branch repeats production's own
- Full floating-point precision stands with no publication, tool, or hand calculation named
- Boundary input equals a private constant, and moves off the limit once that constant changes
- Bound on work is scaled by the constant it checks, or is loose enough for the algorithm it rules out

Forms with the sign of junk are right under a condition:

| [INDEX] | [FORM]                                    | [RIGHT_WHEN]                                                                               |
| :-----: | :---------------------------------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | Formula restated in a test                | Taken from its publication, or a naive algorithm, with one hand-worked case beside it      |
|  [02]   | Subject's own second path as oracle       | Claim is equivalence (cached, parallel), and another test holds the plain path to a source |
|  [03]   | Wrapped library called as oracle          | Subject is the adapter over it: options, layout, order, or lifetime                        |
|  [04]   | Expected value taken from measured output | Same test first checks that output's endpoints, symmetry, and order                        |
|  [05]   | Call count or order asserted              | Work avoided, order, or one release is the promise (retry, cache, rollback)                |
|  [06]   | Hash or bytes pinned                      | Users hold files or keys written in that form                                              |
|  [07]   | Message read from its catalog by key      | Subject is which message appears, its wording free to change                               |
|  [08]   | Exact equality of floating-point values   | Inputs and operations are exact in their representation                                    |

## [03]-[SUPPORT]

Support code is production code for its readers, judged by what each part enforces, hides, and refuses. Read every reader beside it.

Design:

| [INDEX] | [KIND]     | [SIGN]                                                                                                 | [VERDICT] |
| :-----: | :--------- | :----------------------------------------------------------------------------------------------------- | :-------- |
|  [01]   | Unread     | No suite reads it, or suites of its own are its sole readers                                           | Delete    |
|  [02]   | Wrapper    | Function forwards to a runner or package member and decides nothing of its own                         | Delete    |
|  [03]   | Empty type | Type or interface refuses no value, and no reader names it, matches on it, or supplies a second form   | Delete    |
|  [04]   | Gathered   | Functions sharing no state or rule sit in one object, class, or namespace that reads as one export     | Rebuild   |
|  [05]   | Variant    | Overload, flag, mode, or similarly named function per case, where cases differ by a value              | Rebuild   |
|  [06]   | Guard      | Clamp, default, or check answers input that a narrower parameter type cannot express                   | Rebuild   |
|  [07]   | Reshuffled | Change moved, nested, renamed, or split code whose bodies, parameters, and callers stayed as they were | Rebuild   |

Behavior:

| [INDEX] | [KIND]         | [SIGN]                                                                                                     | [VERDICT] |
| :-----: | :------------- | :--------------------------------------------------------------------------------------------------------- | :-------- |
|  [01]   | Second subject | Oracle repeats production's steps or calls its helpers, and shares its mistakes                            | Delete    |
|  [02]   | Circular       | Built on the production function its readers test                                                          | Rebuild   |
|  [03]   | Impossible     | Fixture assigns fields production alone writes, reaching states no caller can                              | Rebuild   |
|  [04]   | Lenient        | Callers repeat one more assertion, or an ignore, skip, or tolerance is set that no case names              | Rebuild   |
|  [05]   | Swallowing     | Broken setup reads as the expected refusal, or teardown ends leftovers and reports none                    | Rebuild   |
|  [06]   | Leaking        | Changes state other tests read: working folder, environment, globals, a role or setting of a shared server | Rebuild   |
|  [07]   | Early work     | Process, file, or network call runs as a module loads, failing before any test has a name                  | Rebuild   |
|  [08]   | Untraceable    | Committed binary or recording has no generator, command, or origin beside it                               | Rebuild   |

Place:

| [INDEX] | [KIND]        | [SIGN]                                                                                                 | [VERDICT] |
| :-----: | :------------ | :----------------------------------------------------------------------------------------------------- | :-------- |
|  [01]   | Buried answer | Expected value, threshold, or assertion sits in a helper or fixture its case never names               | Move      |
|  [02]   | Misplaced     | Shared folder holds what one suite reads, or a suite takes source from a sibling by import or manifest | Move      |
|  [03]   | Copied        | Same builder, folder, fake, or check written more than once, copies disagreeing on a detail            | Merge     |
|  [04]   | Mixed         | Fixtures, benchmarks, and product tooling, or other unrelated subjects, share a file                   | Split     |

- Case sets run against each backend of one contract hold their expected values, as a copy per backend splits the contract
- Suites of support that gives verdicts (matcher, leak check, case runner) stay when they feed it a fault for each rule it enforces
- Process-wide hooks are sound when the runner gives each case its own process, or when that global is the subject and is restored

Domain assertions stay when every condition holds, and are Rebuild otherwise:
- Distinguishing input and expected value are literal arguments at each call site
- One assertion serves one kind of expected outcome and returns no boolean
- Failure is attributed to its calling test and prints a diff, a named law, or its input
- Arguments that pass trivially are refused (one object given as each side of an equality check)

## [04]-[INFRASTRUCTURE]

Hand-written infrastructure fails on its own account and hides what it skips. Each row is Replace, its finding naming the owner at its installed version:

| [INDEX] | [WRITTEN]       | [SIGN]                                                                          | [OWNER]                              |
| :-----: | :-------------- | :------------------------------------------------------------------------------ | :----------------------------------- |
|  [01]   | Server          | Socket or request loop answering success to anything sent                       | Service's container or emulator      |
|  [02]   | Supervisor      | Spawn and kill code, a port picked and released, a log line read as readiness   | Runner's server fixture              |
|  [03]   | Runner          | Own discovery, case loop, setup order, or timeout beside the runner's           | Runner's hooks and limits            |
|  [04]   | Wait            | Sleep, spin, yield, or unexplained step of virtual time that progress relies on | Event, gate, idle signal, fake clock |
|  [05]   | Clock           | Own clock type with no control its platform's or package's lacks                | Platform's or package's fake clock   |
|  [06]   | Temporary files | Folder made and deleted in a suite, or left in the source tree                  | Runner's scoped folder               |
|  [07]   | Comparison      | Absolute difference per component, pixel loop, layout recovered from pixels     | Approximate matcher, layout tree     |
|  [08]   | Generator       | Own random sequence, shapes drawn by arithmetic on a seed                       | Property library with its shrinker   |
|  [09]   | Input events    | Event objects constructed and dispatched where the runner can send real input   | Runner's pointer and keyboard        |
|  [10]   | Vendor parts    | Private files imported, or protocol, file format, or enumeration retyped        | Vendor's command or codec            |
|  [11]   | Platform        | Platform double assembled from another platform's functions                     | Platform's own module as a value     |
|  [12]   | Program text    | Class, module, or script held in a string, unseen by its compiler and linter    | Source file beside its suite         |

Doubles that cannot disagree with their caller (echo every write, accept every flag) are Rebuild.

Forms with the sign of hand-writing are right under a condition:

| [INDEX] | [FORM]                                   | [RIGHT_WHEN]                                                                        |
| :-----: | :--------------------------------------- | :---------------------------------------------------------------------------------- |
|  [01]   | Hand-written peer, bytes, or file writer | Gives what a real one will not on demand, and a real reader accepts its valid form  |
|  [02]   | Fake executable on a sealed path         | Reproduces a version or failure, with one case against the installed tool beside it |
|  [03]   | Poll                                     | Awaited state emits no event, and a deadline bounds it                              |
|  [04]   | Deadline in a suite                      | Bounds another process, and its failure names what never arrived                    |
|  [05]   | Sleep in a child process                 | Timeout that ends it is the subject                                                 |
|  [06]   | Own runner entry point                   | Host must own the main thread, and execution returns to the runner                  |

## [05]-[PROBES]

Machines are legitimate subjects when a product's contract names the platform, the test creates the state it reads, and its expected value is written in the test. Probes let the machine supply the answer, and one commit then gives different verdicts on different machines. Each row is Rebuild:

| [INDEX] | [KIND]            | [SIGN]                                                                                                    |
| :-----: | :---------------- | :-------------------------------------------------------------------------------------------------------- |
|  [01]   | Ambient answer    | Platform, zone, locale, host name, or environment variable decides an input, expected value, or assertion |
|  [02]   | Inventory         | Expected list, or the item picked from it, is whatever is installed, attached, running, or open           |
|  [03]   | Ambient user      | Login shell, real home, preferences, keychain, launch folder, or a child inheriting its environment       |
|  [04]   | Default rendering | Installed font, keyboard layout, or display scale feeds layout or pixels                                  |
|  [05]   | Wall clock        | Real timestamps meet a time window in code, or elapsed real time has an upper bound                       |
|  [06]   | Unmade condition  | Passes because something was never loaded, or a port nobody holds is assumed to stay closed               |
|  [07]   | Wide scan         | Processes, windows, or ports matched by name across the machine                                           |
|  [08]   | Open network      | Public host, registry, or download reached while tests run                                                |
|  [09]   | Silent absence    | Tool or device is missing, and an early return, dropped case, or substitute device leaves the run green   |

Reads of the machine are right under a condition:
- Machine-wide scan -> it refuses to start beside a running host, or finds leftovers by a folder or id the test made
- Device limit -> it places a boundary input, and the verdict on each side is written in the test
- Real time -> a separate process is the subject, and input is stamped relative to now well inside or outside its window
- Closed address -> error under test is raised before any connection, and the address shows that none was tried

## [06]-[ARCHITECTURE]

Test trees are judged with the source tree beside them, as a reader goes from a module to its suite by path and name:

| [INDEX] | [KIND]          | [SIGN]                                                                                               | [VERDICT] |
| :-----: | :-------------- | :--------------------------------------------------------------------------------------------------- | :-------- |
|  [01]   | Joined          | Cases reach unrelated modules, shown by imports, section dividers, or a name joining subjects        | Split     |
|  [02]   | Scattered       | One module's cases spread over suites with no subject telling them apart                             | Merge     |
|  [03]   | Repeated        | Near-identical suite per member for a rule one shared owner decides                                  | Merge     |
|  [04]   | Misfiled        | Cases call entry points of a module with a suite elsewhere, or a data file sits away from its reader | Move      |
|  [05]   | Misnamed        | File or test named for history, mechanism, or proof (regression, issue number, helper, oracle)       | Move      |
|  [06]   | Flat            | Product has folders by concept, and its suites sit in one folder                                     | Move      |
|  [07]   | Overhosted      | Pure logic waits for a licensed host, device, browser, or container                                  | Move      |
|  [08]   | Unowned         | Folder named helpers, common, or utils, with readers in unrelated suites                             | Move      |
|  [09]   | Repository rule | Suite of a package reads the live checkout's manifests, docs, or workflows                           | Move      |
|  [10]   | Tooling         | Runs under the test runner, writes an artifact, asserts nothing a user meets                         | Move      |

Modules and suites with no counterpart by name:

```bash
SOURCE=<source folder> TESTS=<test folder> MARK='<regex of suffixes one side adds to a module name>'
stems() { jq -Rr --arg mark "$MARK" 'split("/")[-1] | sub("\\.[^.]+$"; "") | gsub($mark; "") | ascii_downcase | gsub("[-_]"; "")' | sort -u; }
comm -3 <(git ls-files "$SOURCE" | stems) <(git ls-files "$TESTS" | stems)
```

- Left column names modules with no suite, each a gap once a break in it turns nothing red, as a joined or caller's suite can hold its behavior
- Indented column names suites matching no module, each joined, misnamed, support, or left behind by a deleted module
