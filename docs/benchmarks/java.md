# [JAVA_BENCHMARKS]

Benchmark specification for Rasm's Java: no suite today, the evidence behind it, the triggers that start one, and the form it takes.

## [01]-[VERDICT]

Rasm holds no Java benchmark suite, and `tests/benchmarks/java/` stays absent until a trigger in `[02]` fires:
- Java in Rasm is the `ghidra` skill's bundle: `GhidraScript` classes in the unnamed package and helpers in package `headless`
- Ghidra's OSGi host compiles the bundle at run time, and hk step `javac` compiles it for Error Prone and NullAway alone
- Bundle code has no Nx project, test, or bench target
- JFR samples of `Catalog`, `Graph`, `Decompile`, `Headers`, and `Emu` fall mostly in Ghidra frames (database, Sleigh, `CParser`)
- Native `decompile` processes and JVM, bundle, and project startup hold the rest of a run's wall time
- `Headers` holds the largest owned share, regex passes over every file under each `-I` directory and over whole preprocessor output
- `Emu` step time sits in Sleigh decode per step and callback-enabled uninitialized-byte checks, `Recorder` callbacks holding little
- JMH refuses benchmark classes in the unnamed package, and Java imports no unnamed-package type, so script classes have no JMH entry

## [02]-[TRIGGERS]

Each trigger names evidence and the benchmark it starts:
- Owned samples outnumber Ghidra samples in a script's recording -> pass moves into package `headless`, then a JMH benchmark
- `Emu` gains a second machine (`JitPcodeEmulator`, preloaded image, no callbacks) -> paired steps-per-second case per machine
- `Serve.java` request time grows faster than function count across corpus programs -> end-to-end `Serve.java` benchmark
- Java joins Rasm outside the Ghidra bundle with a build of its own -> JMH module beside it

Diagnosis records the headless JVM, which `analyzeHeadless` configures through `GHIDRA_HEADLESS_JAVA_OPTIONS`:

```bash
GHIDRA_HEADLESS_JAVA_OPTIONS='-XX:StartFlightRecording:method-profiling=max,method-timing=ghidra.app.script.GhidraScript::execute,filename=<logs>/<name>.jfr' \
    <run> -readOnly -postScript <script> <out> <argument>...
jfr view method-timing <logs>/<name>.jfr
jfr print --events jdk.ExecutionSample --stack-depth 128 <logs>/<name>.jfr
```

- Samples count as owned when the innermost bundle frame calls `java.*` code, and as Ghidra's when it calls `ghidra.*` code
- `GhidraScript.execute` holds one `method-timing` row per script run, prescripts included
- `hot-methods` lists leaf frames, which sit in Ghidra and the JDK, so stack prints decide ownership
- Timing filters on bundle classes fail with `NoClassDefFoundError: jdk/jfr/tracing/MethodTracer`, so `method-timing` names Ghidra classes alone
- Felix reads boot delegation from the config map of `BundleHost` alone, so `-Dorg.osgi.framework.bootdelegation` reaches no bundle
- `@importpackage jdk.jfr.tracing` fails bundle resolution, as `BundleHost` exports classpath packages alone
- `cpu-time-hot-methods` reads `jdk.CPUTimeSample`, which JFR records on Linux alone

## [03]-[PACKAGES]

Packages a triggered suite uses:

| [INDEX] | [PACKAGE]                                  | [ROLE]                                                               |
| :-----: | :----------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | JMH `jmh-core`, `jmh-generator-annprocess` | Forks, warmup, `@State`, `@Param`, `Blackhole`, JSON raw samples     |
|  [02]   | JMH profilers                              | `gc`, `comp`, `jfr`, `async`, `xctracenorm`, `perfnorm`              |
|  [03]   | JFR (`jdk.jfr`, `jfr` tool)                | End-to-end script sampling, method timing on Ghidra frames, GC views |

JMH's annotation processor joins one `javac` call over the bundle and Ghidra's jars, the classpath hk step `javac` already assembles, and `org.openjdk.jmh.Main` runs the generated benchmark list. JMH 1.37 is the newest release, and `openjdk/jmh` master holds the `xctrace` fix for Xcode 26.4 and later that `xctracenorm` needs on current Xcode, so a suite builds JMH from master until a release follows.

Rejected:

| [INDEX] | [CANDIDATE]                                 | [REASON]                                                                     |
| :-----: | :------------------------------------------ | :--------------------------------------------------------------------------- |
|  [01]   | `System.nanoTime` loop in `main`            | No warmup, forks, or dead-code guard, Ghidra's `DatabaseBenchMarks` form     |
|  [02]   | Caliper                                     | Deprecated by its maintainers in favor of JMH                                |
|  [03]   | Gradle or Maven JMH plugin                  | Second build of a bundle that `javac` and Ghidra already compile             |
|  [04]   | JMH `SingleShotTime` over `analyzeHeadless` | Times JVM, bundle, and project startup, which `Serve.java` already pays once |
|  [05]   | Standalone async-profiler                   | JMH `-prof async` drives it per fork, JFR samples without it                 |

## [04]-[LAYOUT]

Layout once a trigger fires, after JDK `test/micro`, Lucene `benchmark-jmh`, and RoaringBitmap `jmh`:
- Microbenchmarks: `tests/benchmarks/java/headless/<Subject>Benchmark.java` in package `headless`, the package under test, with package-private access
- End-to-end plans: `tests/benchmarks/java/ghidra/<script>/` holds a `Serve.java` request plan or an `Emu.java` plan per case
- Header inputs: SDK trees from `xcrun --show-sdk-path`, the path a `@Param` so ledger rows from different SDKs never pair
- Binary inputs: `tests/support/java/bench/corpus/` holds binaries built from pinned source, never system binaries
- Classes: `<Subject>Benchmark` with one `@Benchmark` method per operation, named for the operation (`resolve`, `rewrite`, `step`)
- Parameters: `@Param` fields name their axis (`sdk`, `machine`), enums for distributions after RoaringBitmap's `DataDistribution`
- State: `@State(Scope.Benchmark)` holds immutable inputs built in `@Setup(Level.Trial)`, `Scope.Thread` holds mutable state per thread

## [05]-[VALIDITY]

Rules each benchmark meets:
- Workloads: real inputs at full size (a whole SDK `usr/include`, the largest corpus program), never one small case
- Dead code: results return from `@Benchmark` or go to `Blackhole.consume`, inputs sit in non-final `@State` fields
- Streams: results fold every element (`mapToLong(String::length).sum()`), as `Stream.count()` skips `map` stages when its source knows its size
- Setup: file reads, project open, and program decode run in `@Setup(Level.Trial)`, `Level.Invocation` only for state a call consumes
- Statistics: five forks of five measurement iterations, as JIT decisions vary per fork and the ledger compares rounds per fork
- Warmup: iterations until C2 compiles the hot path, checked once with `-prof comp`
- Noise: macOS runs on mains power with Low Power Mode off, so ledger baselines stay per host
- Noise: end-to-end runs fix `-max-cpu`, as decompiles start up to min(cores + 1, 10) native processes

## [06]-[MEASUREMENTS]

Metrics beyond wall time:

| [INDEX] | [METRIC]             | [SOURCE]                                                   | [BUDGET]       |
| :-----: | :------------------- | :--------------------------------------------------------- | :------------- |
|  [01]   | Bytes per operation  | `-prof gc`, `gc.alloc.rate.norm`                           | `ceiling`      |
|  [02]   | GC count and time    | `-prof gc`, `gc.count`, `gc.time`                          | `ceiling`      |
|  [03]   | Instructions, cycles | `-prof xctracenorm` (macOS), `-prof perfnorm` (Linux, PMU) | `instructions` |
|  [04]   | Steps per second     | `[RUNS]` row `steps` over the `Serve.java` reply time      | `latency`      |
|  [05]   | Hot frames           | `-prof jfr`, `-prof async`, `jfr print` stacks             | Diagnostic     |
|  [06]   | Child process CPU    | `/usr/bin/time -l` (macOS), `-v` (Linux) over the run      | Diagnostic     |

`xctracenorm` records through the CPU Counters instrument, with JMH's bundled template unless `template=` names one.

## [07]-[INTEGRATION]

Flow from run to `tests/benchmarks/ledger/decision.tsv`:
1. Target `bench` runs `org.openjdk.jmh.Main` with `-rf json -rff <artifact>` and the profilers of `[06]`
2. Decoder maps each benchmark and `@Param` set to a `Suite` entry, `primaryMetric.rawData` to per-fork `rounds`, secondary metrics to budgets
3. `BenchGate` compares against the baseline (Mann-Whitney U, Benjamini-Hochberg from ten timed metrics, P90 bootstrap) and appends ledger rows
4. Header benchmarks read the macOS SDK, so target `bench` runs on the Mac, and `ci-java` keeps `javac`, `pmd`, and `google-java-format`

End-to-end runs start one `Serve.java` process per fork and read elapsed time from each reply, which `Serve.answer` prints at a tenth of a second and widens to nanoseconds before gating.

## [08]-[PATTERNS]

Microbenchmark over a real tree, input read once per trial, every result folded:

```java
package headless;

import module java.base;

import org.apache.commons.io.function.Uncheck;
import org.openjdk.jmh.annotations.*;

@State(Scope.Benchmark)
@Fork(5)
@Warmup(iterations = 5)
@Measurement(iterations = 5)
public class OverlayBenchmark {
    @Param("<sdk>")
    String sdk;

    List<String> headers;

    @Setup(Level.Trial)
    public void read() throws IOException {
        try (Stream<Path> files =
                Files.find(
                        Path.of(sdk, "usr", "include"),
                        Integer.MAX_VALUE,
                        (_, file) -> file.isRegularFile())) {
            headers =
                    files.map(file ->
                                    Uncheck.get(() ->
                                            Files.readString(file, StandardCharsets.ISO_8859_1)))
                            .toList();
        }
    }

    @Benchmark
    public long resolve() {
        return headers.stream().map(Overlay::resolve).mapToLong(String::length).sum();
    }
}
```

`Overlay.resolve` stands for the include pass after it moves out of `Headers` into package `headless`, and the run passes `-p sdk=$(xcrun --show-sdk-path)`.

Anti-patterns beside the fix:

| [INDEX] | [ANTI_PATTERN]                               | [FIX]                                               |
| :-----: | :------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Benchmark of a script calling one Ghidra API | No benchmark, the triggers of `[02]` decide         |
|  [02]   | Benchmark class in the unnamed package       | Pass in package `headless`, benchmark beside it     |
|  [03]   | `Stream.count()` over a `map` stage          | Fold each result (`mapToLong(...).sum()`)           |
|  [04]   | One small input                              | Whole SDK tree or largest corpus program            |
|  [05]   | Input in a `static final` field              | `@State` field built in `@Setup(Level.Trial)`       |
|  [06]   | `@Fork(1)` or `@Fork(0)`                     | Five forks, one ledger round each                   |
|  [07]   | Fresh `analyzeHeadless` per sample           | Warm `Serve.java` process, one per fork             |
|  [08]   | JFR `method-timing` on a bundle class        | `method-profiling` samples, timing on Ghidra frames |

## [09]-[TARGETS]

Rasm needs no Java benchmark today. Paths each trigger reaches first:

| [INDEX] | [SYMBOL]                    | [WORK]                                                                      | [METRIC]         |
| :-----: | :-------------------------- | :-------------------------------------------------------------------------- | :--------------- |
|  [01]   | `Headers.Include.patch`     | `HAS_INCLUDE` and `SCOPED_CONDITION` over every file under each `-I` folder | Wall, bytes      |
|  [02]   | `Headers.Header.parse`      | `ARRAY_PARAMETER` and `FLOAT_SUFFIX` over whole preprocessor output         | Wall, bytes      |
|  [03]   | `Headers.Defines.getParams` | Copy of the buffer's remainder and a token scan per macro call              | Wall per call    |
|  [04]   | `Emu.Recorder.execute`      | Interpreted step loop, `AddressSet.add` per executed instruction            | Steps per second |
|  [05]   | `Serve.answer`              | Request intake, program cache, script run, save                             | Wall per request |
|  [06]   | `Catalog.run`, `Graph.run`  | Callers, callees, and referrers per function through Ghidra                 | Wall, bytes      |
|  [07]   | `Functions.decompile`       | `ParallelDecompiler` over seeds, native processes outside the JVM           | Wall, child CPU  |

`Apply`, `Rtti`, `Stubs`, `CallSites`, and `Drop` run Ghidra transactions, decompiles, the C parser, or data-type lookups per row, and their owned code formats rows.

## [10]-[SOURCES]

Sources read:
- `plugins/shared/tool/skills/ghidra/{scripts/,SKILL.md}`, `.config/hk.pkl` steps `javac` and `pmd`, `flake.nix` environment `java`
- `libs/typescript/developer/nx/benchmark/{gate,policy,sample,suite}.ts`, `.github/workflows/ci.yml` row `ci-java`
- `openjdk/jmh` `ProfilerFactory.java`, `XCTraceNormProfiler.java`, `BenchmarkGenerator.java` (`validateBenchmark`), `Param.java`
- `openjdk/jmh-jdk-microbenchmarks` `micros-javac`, `openjdk/jdk` `test/micro/org/openjdk/bench/`
- `netty/netty` `microbench/`, `apache/lucene` `lucene/benchmark-jmh/`, `RoaringBitmap/RoaringBitmap` `jmh/`, `FasterXML/jackson-benchmarks`
- `NationalSecurityAgency/ghidra` `Ghidra_12.2_build`: `DatabaseBenchMarks`, `BundleHost`, `GhidraSourceBundle`, `JitPcodeEmulator`
- `apache/felix-dev` `framework/.../Felix.java` (boot delegation from the config map), `google/caliper` repository description
- Ghidra release `support/analyzeHeadless` (`GHIDRA_HEADLESS_JAVA_OPTIONS`), JDK `jfr help view`, `Stream.count` API documentation
