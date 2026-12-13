import module java.base;

import com.google.common.collect.ImmutableMultiset;
import com.google.common.collect.Multiset;
import com.google.common.collect.Streams;

import emulation.Convention;
import emulation.Launch;
import emulation.Layout;
import emulation.Machine;
import emulation.Plan;
import emulation.Stub;
import emulation.Trace;

import headless.Fault;
import headless.Report;
import headless.Result;
import headless.Script;
import headless.Usage;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Emu extends Script {
    @Override
    protected String body() throws Exception {
        var usage = new Usage(getScriptName(), "out", "<plan>");
        Usage.Operands operands = usage.split(getScriptArgs());
        String file =
                usage.value(
                        Result.cond(
                                operands.rest().size() == 1,
                                operands.rest()::getFirst,
                                () -> new Fault.Refused(
                                        "Arguments name %s plans".formatted(operands.rest().size()))));
        Plan plan = usage.value(Plan.read(Path.of(file)));
        Layout layout = usage.value(Layout.of(currentProgram));
        Convention convention = usage.value(Convention.of(currentProgram));
        List<Stub> stubs = Stub.of(currentProgram, layout);
        Set<String> names = stubs.stream().map(Stub::name).collect(Collectors.toUnmodifiableSet());
        List<Launch> launches =
                usage.values(
                        Streams.<Result<Launch>>concat(
                                plan.stubs().keySet().stream()
                                        .filter(Predicate.not(names::contains))
                                        .<Result<Launch>>map(name ->
                                                new Result.Failure<>(
                                                        new Fault.Invalid(
                                                                "Stub", name, "names no external function"))),
                                ImmutableMultiset.copyOf(
                                                plan.runs().stream()
                                                        .map(Plan.Run::id)
                                                        .filter(Objects::nonNull)
                                                        .iterator())
                                        .entrySet()
                                        .stream()
                                        .filter(entry -> entry.getCount() > 1)
                                        .map(Multiset.Entry::getElement)
                                        .<Result<Launch>>map(id ->
                                                new Result.Failure<>(
                                                        new Fault.Invalid("Id", id, "repeats in another run"))),
                                Streams.mapWithIndex(
                                        plan.runs().stream(),
                                        (run, index) ->
                                                Launch.prepare(currentProgram, run, plan.budget(run), convention)
                                                        .mapFaults(fault ->
                                                                new Fault.Within("Run", index, fault)))));
        Stream<Machine> machines =
                launches.stream()
                        .gather(
                                Gatherers.<Launch, Machine>scan(
                                        () -> null,
                                        (previous, launch) ->
                                                launch.machines() == Launch.Machines.KEPT && previous != null
                                                        ? previous
                                                        : new Machine(
                                                                currentProgram,
                                                                layout,
                                                                convention,
                                                                stubs,
                                                                plan.stubs())));
        List<Trace> traces =
                Streams.zip(
                                launches.stream().takeWhile(_ -> !Script.MONITOR.get().isCancelled()),
                                machines,
                                (launch, machine) -> machine.run(launch))
                        .toList();
        Script.MONITOR.get().checkCancelled();
        List<Report.Section> sections =
                Stream.concat(
                                Stream.of(
                                        Report.Section.rows("LAYOUT", layout.rows()),
                                        Report.Section.rows(
                                                "STUBS",
                                                stubs.stream().map(stub -> stub.row(plan.stubs())).toList())),
                                Arrays.stream(Trace.Column.values())
                                        .map(column ->
                                                Report.Section.rows(
                                                        column.name(),
                                                        traces.stream()
                                                                .flatMap(trace -> trace.rows(column))
                                                                .toList())))
                        .toList();
        return new Report(currentProgram, sections, operands.rest()).write(operands.out());
    }
}
