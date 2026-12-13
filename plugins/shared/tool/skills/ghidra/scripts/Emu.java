import module java.base;

import com.google.common.collect.Streams;

import emulation.Convention;
import emulation.Launch;
import emulation.Layout;
import emulation.Machine;
import emulation.Plan;
import emulation.Stub;
import emulation.Trace;

import ghidra.app.script.GhidraScript;

import headless.Report;
import headless.Result;
import headless.Usage;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Emu extends GhidraScript {
    @Override
    public void run() throws Exception {
        var usage = new Usage(getScriptName(), "<out> <plan>");
        String[] args = getScriptArgs();
        Path out = usage.out(args);
        List<String> operands = usage.operands(args);
        usage.reject(
                Stream.of("Arguments name %s plans".formatted(operands.size()))
                        .filter(_ -> operands.size() != 1));
        Plan plan = usage.values(Stream.of(Plan.read(Path.of(operands.getFirst())))).getFirst();
        var layout = Layout.of(currentProgram);
        Convention convention = usage.values(Stream.of(Convention.of(currentProgram))).getFirst();
        List<Stub> stubs = Stub.of(currentProgram, layout);
        Set<String> names = stubs.stream().map(Stub::name).collect(Collectors.toUnmodifiableSet());
        Set<String> repeated =
                plan.runs().stream()
                        .map(Plan.Run::id)
                        .filter(Objects::nonNull)
                        .collect(Collectors.groupingBy(id -> id, Collectors.counting()))
                        .entrySet()
                        .stream()
                        .filter(entry -> entry.getValue() > 1)
                        .map(Map.Entry::getKey)
                        .collect(Collectors.toUnmodifiableSet());
        List<Launch> launches =
                usage.values(
                        Stream.concat(
                                plan.stubs().keySet().stream()
                                        .filter(Predicate.not(names::contains))
                                        .map(name ->
                                                new Result.Failure<Launch>(
                                                        "Stub `%s` names no external function"
                                                                .formatted(name))),
                                Streams.mapWithIndex(
                                        plan.runs().stream(),
                                        (run, index) ->
                                                Launch.prepare(
                                                        currentProgram,
                                                        plan,
                                                        run,
                                                        index,
                                                        repeated,
                                                        convention))));
        List<Trace> traces =
                launches.stream()
                        .takeWhile(_ -> !monitor.isCancelled())
                        .gather(
                                Gatherer.<Launch, AtomicReference<Machine>, Trace>ofSequential(
                                        AtomicReference::new,
                                        Gatherer.Integrator.ofGreedy((current, launch, sink) ->
                                                sink.push(
                                                        current.updateAndGet(previous ->
                                                                        launch.keep()
                                                                                        && previous
                                                                                                != null
                                                                                ? previous
                                                                                : Machine.start(
                                                                                        currentProgram,
                                                                                        layout,
                                                                                        convention,
                                                                                        stubs,
                                                                                        plan
                                                                                                .stubs()))
                                                                .run(launch)))))
                        .toList();
        monitor.checkCancelled();
        var report =
                new Report(
                        currentProgram,
                        Stream.concat(
                                        Stream.of(
                                                Report.Section.rows("LAYOUT", layout.rows()),
                                                Report.Section.rows(
                                                        "STUBS",
                                                        stubs.stream()
                                                                .map(stub -> stub.row(plan.stubs()))
                                                                .toList())),
                                        Arrays.stream(Trace.Column.values())
                                                .map(column ->
                                                        Report.Section.rows(
                                                                column.name(),
                                                                traces.stream()
                                                                        .flatMap(trace ->
                                                                                column
                                                                                        .of(trace)
                                                                                        .stream())
                                                                        .toList())))
                                .toList(),
                        operands);
        println(report.write(out));
    }
}
