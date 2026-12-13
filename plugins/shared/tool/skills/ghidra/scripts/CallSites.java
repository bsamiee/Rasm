import module java.base;

import callgraph.Functions;
import callgraph.Selection;

import com.google.common.collect.ImmutableListMultimap;
import com.google.common.collect.ImmutableMap;
import com.google.common.collect.Maps;
import com.google.common.collect.Multimaps;

import decompiler.Call;
import decompiler.Decompilation;

import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;

import headless.Fault;
import headless.Report;
import headless.Result;
import headless.Script;
import headless.Setting;

import objc.MessageStubs;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class CallSites extends Script {
    @Override
    protected String body() throws Exception {
        Selection selection =
                Selection.parse(
                        getScriptName(),
                        EnumSet.of(Setting.TIMEOUT, Setting.PAYLOAD),
                        currentProgram,
                        getScriptArgs());
        List<Function> targets =
                selection.seeds().stream().map(Functions::thunked).distinct().toList();
        ImmutableListMultimap<Address, Call.Callee> callees =
                Multimaps.index(
                        targets.stream().flatMap(CallSites::callees).iterator(),
                        callee -> callee.function().getEntryPoint());
        ImmutableMap<Function, List<Function>> callers =
                Maps.toMap(targets, target -> Functions.callers(target).toList());
        Result<ImmutableMap<Function, Result<List<Result<Call>>>>> decompiled =
                Decompilation.run(
                        currentProgram,
                        callers.values().stream().flatMap(List::stream).distinct().toList(),
                        selection.limits(),
                        results -> Call.read(results, callees));
        List<Result<Call>> results =
                decompiled.values()
                        .flatMap(all -> all.entrySet().stream())
                        .flatMap(entry ->
                                switch (entry.getValue()) {
                                    case Result.Success(var found) -> found.stream();
                                    case Result.Failure(var faults) ->
                                            Stream.of(
                                                    new Result.Failure<Call>(faults)
                                                            .mapFaults(fault ->
                                                                    new Fault.AtAddress(
                                                                            entry.getKey().getEntryPoint(),
                                                                            entry.getKey().getName(true),
                                                                            fault)));
                                })
                        .toList();
        ImmutableListMultimap<Function, Call> calls =
                Multimaps.index(
                        results.stream()
                                .flatMap(Result::values)
                                .sorted(
                                        Comparator.comparing(Call::caller, Functions.BY_ENTRY)
                                                .thenComparing(Call::address))
                                .iterator(),
                        call -> call.callee().target());
        var report =
                new Report(
                        currentProgram,
                        List.of(
                                new Report.Section(
                                        "CALLS",
                                        calls.size(),
                                        targets.stream()
                                                .flatMap(target ->
                                                        rows(target, callers.get(target), calls.get(target)))
                                                .toList()),
                                Report.Section.faults(
                                        "FAILED",
                                        Stream.concat(
                                                decompiled.faults(),
                                                results.stream().flatMap(Result::faults)))),
                        selection.arguments());
        return report.write(selection.out());
    }

    // --- [CALLEES]

    private static Stream<Call.Callee> callees(Function target) {
        List<Function> direct = Stream.concat(Stream.of(target), Functions.thunks(target)).toList();
        return Stream.concat(
                direct.stream().map(function -> new Call.Callee.Direct(function, target)),
                direct.stream()
                        .flatMap(function ->
                                function.getCallingFunctions(Script.MONITOR.get()).stream())
                        .filter(MessageStubs::isStub)
                        .distinct()
                        .map(stub -> new Call.Callee.Stub(stub, target, MessageStubs.selector(stub))));
    }

    // --- [ROWS]

    private static Stream<String> rows(Function target, List<Function> callers, List<Call> calls) {
        String name = target.getName(true);
        return Stream.concat(
                Stream.of(
                        Report.subdivider(name),
                        "// %s @ %s callers=%s calls=%s"
                                .formatted(name, target.getEntryPoint(), callers.size(), calls.size())),
                calls.stream().map(Call::row));
    }
}
