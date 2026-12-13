# [JAVA_BENCHMARKS]

Benchmark guide for Java: when Java code earns a suite, the triggers that start one, the diagnosis in place of a suite, and the form a triggered suite takes. Use `docs/benchmarks/gate.md` for metric classes, statistics, thresholds, baseline keys, the ledger, and hosts.

## [01]-[VERDICT]

Java code earns a suite only when it computes over data it owns, as code that drives a host spends its time in that host:
- Ghidra scripts run inside Ghidra's OSGi host, and their recordings fall mostly in Ghidra frames and native `decompile` processes
- JVM, bundle, and project startup dominate a fresh `analyzeHeadless` run, which a warm `Serve.java` process pays once
- JMH refuses unnamed-package benchmark classes, and Java imports no unnamed-package type, so a script pass moves into a named package first
- `tests/benchmarks/java/` stays absent until a trigger in `[02]` fires

## [02]-[TRIGGERS]

Each trigger names evidence and the benchmark it starts:
- Owned samples outnumber Ghidra samples in a script's recording -> pass moves into package `headless`, then a JMH benchmark
- `Emu` gains a second machine (`JitPcodeEmulator`, preloaded image, no callbacks) -> paired step-time case per machine
- `Serve.java` request time grows faster than function count across corpus programs -> end-to-end `Serve.java` benchmark
- Java joins Rasm outside the Ghidra bundle with a build of its own -> JMH module beside it

## [03]-[DIAGNOSIS]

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

## [04]-[SUITE_FORM]

Packages a triggered suite uses:

| [INDEX] | [PACKAGE]                                  | [ROLE]                                                               |
| :-----: | :----------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | JMH `jmh-core`, `jmh-generator-annprocess` | Forks, warmup, `@State`, `@Param`, `Blackhole`, JSON raw samples     |
|  [02]   | JMH profilers                              | `gc`, `comp`, `jfr`, `async`, `xctracenorm`, `perfnorm`              |
|  [03]   | JFR (`jdk.jfr`, `jfr` tool)                | End-to-end script sampling, method timing on Ghidra frames, GC views |

JMH's annotation processor joins one `javac` call over the bundle and Ghidra's jars, the classpath hk step `javac` already assembles, and `org.openjdk.jmh.Main` runs the generated benchmark list. JMH releases can lag the `xctrace` output format of current Xcode, and `xctracenorm` needs a JMH build that reads it, so a suite builds JMH from master while the latest release cannot.

Rejected:

| [INDEX] | [CANDIDATE]                                 | [REASON]                                                                     |
| :-----: | :------------------------------------------ | :--------------------------------------------------------------------------- |
|  [01]   | `System.nanoTime` loop in `main`            | No warmup, forks, or dead-code guard, Ghidra's `DatabaseBenchMarks` form     |
|  [02]   | Caliper                                     | Deprecated by its maintainers in favor of JMH                                |
|  [03]   | Gradle or Maven JMH plugin                  | Second build of a bundle that `javac` and Ghidra already compile             |
|  [04]   | JMH `SingleShotTime` over `analyzeHeadless` | Times JVM, bundle, and project startup, which `Serve.java` already pays once |
|  [05]   | Standalone async-profiler                   | JMH `-prof async` drives it per fork, JFR samples without it                 |

Layout, after JDK `test/micro`, Lucene `benchmark-jmh`, and RoaringBitmap `jmh`:
- Microbenchmarks: `tests/benchmarks/java/headless/<Subject>Benchmark.java` in package `headless`, the package under test, with package-private access
- End-to-end plans: `tests/benchmarks/java/ghidra/<script>/` holds a `Serve.java` request plan or an `Emu.java` plan per case
- Header inputs: SDK trees from `xcrun --show-sdk-path`, the path a `@Param` so ledger rows from different SDKs never pair
- Binary inputs: `tests/support/java/bench/corpus/` holds binaries built from pinned source, never system binaries
- Classes: `<Subject>Benchmark` with one `@Benchmark` method per operation, named for the operation (`resolve`, `rewrite`, `step`)
- Parameters: `@Param` fields name their axis (`sdk`, `machine`), enums for distributions after RoaringBitmap's `DataDistribution`
- State: `@State(Scope.Benchmark)` holds immutable inputs built in `@Setup(Level.Trial)`, `Scope.Thread` holds mutable state per thread

Validity rules:
- Workloads: real inputs at full size (a whole SDK `usr/include`, the largest corpus program), never one small case
- Dead code: results return from `@Benchmark` or go to `Blackhole.consume`, inputs sit in non-final `@State` fields
- Streams: results fold every element (`mapToLong(String::length).sum()`), as `Stream.count()` skips `map` stages when its source knows its size
- Setup: file reads, project open, and program decode run in `@Setup(Level.Trial)`, `Level.Invocation` only for state a call consumes
- Warmup: iterations until C2 compiles the hot path, checked once with `-prof comp`
- End-to-end runs fix `-max-cpu`, as decompiles start up to min(cores + 1, 10) native processes

Metrics and their JMH sources:

| [INDEX] | [METRIC]                 | [SOURCE]                                                   | [CLASS]         |
| :-----: | :----------------------- | :--------------------------------------------------------- | :-------------- |
|  [01]   | `wall_ns`                | `avgt` primary metric, per operation or per emulated step  | Timing          |
|  [02]   | `alloc_bytes`            | `-prof gc`, `gc.alloc.rate.norm`                           | Sampled         |
|  [03]   | `gc_collections`         | `-prof gc`, `gc.count` per operation                       | Sampled         |
|  [04]   | `instructions`, `cycles` | `-prof xctracenorm` (macOS), `-prof perfnorm` (Linux, PMU) | Sampled, timing |
|  [05]   | Hot frames               | `-prof jfr`, `-prof async`, `jfr print` stacks             | Diagnostic      |
|  [06]   | Child process CPU        | `/usr/bin/time -l` (macOS), `-v` (Linux) over the run      | Diagnostic      |

Integration:
- Target `bench` runs `org.openjdk.jmh.Main` with `-rf json -rff <artifact>` and the profilers above
- Decoder maps each benchmark and `@Param` set to a `Suite` entry, each fork's `primaryMetric.rawData` to one round
- Configuration `paired` alternates single-fork JMH processes of the base and head bundles, one round per fork
- Header benchmarks read the macOS SDK, so `bench` runs on the owner's Mac (`macbook-hosts`), and `ci-java` keeps its hk steps
- End-to-end runs start one `Serve.java` process per fork and read elapsed time from each reply
- `Serve.answer` prints elapsed time at a tenth of a second and widens it to nanoseconds before an end-to-end case gates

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

| [INDEX] | [ANTI_PATTERN]                               | [FIX]                                                |
| :-----: | :------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Benchmark of a script calling one Ghidra API | No benchmark, the triggers of `[02]` decide          |
|  [02]   | Benchmark class in the unnamed package       | Pass in package `headless`, benchmark beside it      |
|  [03]   | `Stream.count()` over a `map` stage          | Fold each result (`mapToLong(...).sum()`)            |
|  [04]   | One small input                              | Whole SDK tree or largest corpus program             |
|  [05]   | Input in a `static final` field              | `@State` field built in `@Setup(Level.Trial)`        |
|  [06]   | `@Fork(0)`, or forks pooled into one series  | One round per fork, fork count from the gate formula |
|  [07]   | Fresh `analyzeHeadless` per sample           | Warm `Serve.java` process, one per fork              |
|  [08]   | JFR `method-timing` on a bundle class        | `method-profiling` samples, timing on Ghidra frames  |
|  [09]   | Steps per second as a metric                 | `wall_ns` of one emulated step                       |
