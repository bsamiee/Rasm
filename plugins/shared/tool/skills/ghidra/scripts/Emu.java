import module java.base;

import emulation.Convention;
import emulation.Layout;
import emulation.Machine;
import emulation.Plan;
import emulation.Stub;
import emulation.Trace;

import headless.ReportScript;
import headless.Result;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public class Emu extends ReportScript {
    private record Launch(List<Stub> stubs, List<Plan.Run> runs) {}

    @Override
    protected String form() {
        return "<out> <plan>";
    }

    @Override
    protected List<Section> sections(List<String> operands) throws Exception {
        var file = Path.of(nonEmpty(operands, "plan").getFirst());
        none(operands.subList(1, operands.size()));
        Plan plan = value(Plan.read(file, currentProgram));
        Layout layout = value(Layout.of(currentProgram));
        Convention convention = value(Convention.of(currentProgram));
        Result<List<Stub>> stubs = Stub.of(currentProgram, layout, convention, plan.stubs());
        Launch launch = value(stubs.zip(plan.check(), Launch::new));
        Supplier<Machine> fresh =
                () -> new Machine(currentProgram, layout, convention, launch.stubs());
        var machines =
                Gatherer.<Plan.Run, AtomicReference<Machine>, Trace>ofSequential(
                        AtomicReference::new,
                        (machine, run, down) ->
                                !MONITOR.get().isCancelled()
                                        && down.push(
                                                machine.updateAndGet(previous ->
                                                                run.keep() && previous != null
                                                                        ? previous
                                                                        : fresh.get())
                                                        .run(run)));
        List<Trace> traces = launch.runs().stream().gather(machines).toList();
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
                                new Section(
                                        "STUBS", launch.stubs().stream().map(Stub::row).toList())),
                        columns)
                .toList();
    }
}
