import module java.base;

import com.google.common.collect.Streams;

import emulation.Convention;
import emulation.Layout;
import emulation.Machine;
import emulation.Plan;
import emulation.Stub;
import emulation.Trace;

import headless.ReportScript;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Emu extends ReportScript {
    @Override
    protected String form() {
        return "<out> <plan>";
    }

    @Override
    protected List<Section> sections(List<String> operands) throws Exception {
        Path file = Path.of(nonEmpty(operands, "plan").getFirst());
        none(operands.subList(1, operands.size()));
        Plan plan = value(Plan.read(file, currentProgram));
        Layout layout = value(Layout.of(currentProgram));
        Convention convention = value(Convention.of(currentProgram));
        List<Stub> stubs = Stub.of(currentProgram, layout, plan.stubs());
        Set<String> externals =
                stubs.stream().map(Stub::name).collect(Collectors.toUnmodifiableSet());
        List<Plan.Run> runs = value(plan.check(externals)).runs();
        Supplier<Machine> fresh = () -> new Machine(currentProgram, layout, convention, stubs);
        Stream<Machine> machines =
                runs.stream()
                        .gather(
                                Gatherers.<Plan.Run, Machine>scan(
                                        () -> null,
                                        (previous, run) ->
                                                run.keep() && previous != null
                                                        ? previous
                                                        : fresh.get()));
        List<Trace> traces =
                Streams.zip(
                                runs.stream().takeWhile(_ -> !MONITOR.get().isCancelled()),
                                machines,
                                (run, machine) -> machine.run(run, plan.budget(run)))
                        .toList();
        MONITOR.get().checkCancelled();
        Stream<Section> columns =
                Arrays.stream(Trace.Column.values())
                        .map(column ->
                                new Section(
                                        column.name(),
                                        traces.stream()
                                                .flatMap(trace -> trace.rows(column))
                                                .toList()));
        return Stream.concat(
                        Stream.of(
                                new Section("LAYOUT", layout.rows()),
                                new Section("STUBS", stubs.stream().map(Stub::row).toList())),
                        columns)
                .toList();
    }
}
