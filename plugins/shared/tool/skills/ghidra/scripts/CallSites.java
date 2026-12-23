import module java.base;

import callgraph.Functions;
import callgraph.Selection;
import callgraph.Selection.Setting;

import com.google.common.collect.ImmutableListMultimap;
import com.google.common.collect.ImmutableSet;
import com.google.common.collect.ImmutableSetMultimap;
import com.google.common.collect.Maps;
import com.google.common.collect.Multimaps;

import decompilation.Call;
import decompilation.Decompilation;

import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;

import headless.ReportScript;
import headless.Result;

import objc.MessageStubs;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public class CallSites extends ReportScript {

    // --- [REPORT]

    private static final Set<Setting> SETTINGS = EnumSet.of(Setting.TIMEOUT, Setting.PAYLOAD);

    @Override
    protected String form() {
        return "<out> " + Selection.form(SETTINGS);
    }

    @Override
    protected List<Section> sections(List<String> operands) throws Exception {
        Selection selection = value(Selection.parse(SETTINGS, currentProgram, operands));
        List<Function> targets =
                selection.seeds().stream().map(Functions::thunked).distinct().toList();
        ImmutableListMultimap<Address, Call.Callee> callees =
                Multimaps.index(
                        targets.stream().flatMap(CallSites::callees).iterator(),
                        callee -> callee.function().getEntryPoint());
        ImmutableSetMultimap<Function, Function> callers =
                targets.stream()
                        .collect(
                                ImmutableSetMultimap.flatteningToImmutableSetMultimap(
                                        target -> target, Functions::callers));
        Result.Parts<List<Result<Call>>> decompiled =
                Decompilation.run(
                        currentProgram,
                        Maps.toMap(
                                ImmutableSet.copyOf(callers.values()),
                                caller -> caller.getName(true)),
                        selection.limits(),
                        results -> Call.read(results, callees));
        Result.Parts<Call> read =
                Result.partition(decompiled.values().stream().flatMap(List::stream));
        Comparator<Call> order =
                Comparator.comparing(Call::caller, Functions.BY_ENTRY).thenComparing(Call::address);
        ImmutableListMultimap<Function, Call> calls =
                Multimaps.index(
                        read.values().stream().sorted(order).iterator(),
                        call -> call.callee().target());
        List<String> rows =
                targets.stream()
                        .flatMap(target -> rows(target, callers.get(target), calls.get(target)))
                        .toList();
        return List.of(
                new Section("CALLS", calls.size(), rows),
                Section.faults("FAILED", decompiled, read));
    }

    // --- [CALLEES]

    private static Stream<Call.Callee> callees(Function target) {
        List<Function> direct = Stream.concat(Stream.of(target), Functions.thunks(target)).toList();
        return Stream.concat(
                direct.stream().map(function -> new Call.Callee.Direct(function, target)),
                direct.stream()
                        .flatMap(Functions::calling)
                        .filter(MessageStubs::isStub)
                        .distinct()
                        .map(stub ->
                                new Call.Callee.Stub(stub, target, MessageStubs.selector(stub))));
    }

    // --- [ROWS]

    private static Stream<String> rows(Function target, Set<Function> callers, List<Call> calls) {
        String name = target.getName(true);
        String counts =
                "// %s @ %s callers=%s calls=%s"
                        .formatted(name, target.getEntryPoint(), callers.size(), calls.size());
        return Stream.concat(
                Stream.of(Section.subdivider(name), counts), calls.stream().map(Call::row));
    }
}
