import module java.base;

import callgraph.Functions;
import callgraph.Selection;

import decompiler.Call;
import decompiler.Decompilation;

import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;

import headless.Report;
import headless.Result;
import headless.Setting;

import objc.MessageStubs;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class CallSites extends GhidraScript {
    @Override
    public void run() throws Exception {
        Selection selection =
                Selection.parse(
                        getScriptName(),
                        EnumSet.of(Setting.TIMEOUT, Setting.PAYLOAD),
                        currentProgram,
                        getScriptArgs());
        List<Function> targets =
                selection.seeds().stream().map(Functions::thunked).distinct().toList();
        Map<Address, List<Call.Callee>> callees =
                targets.stream()
                        .flatMap(this::callees)
                        .collect(
                                Collectors.groupingBy(
                                        callee -> callee.function().getEntryPoint(),
                                        Collectors.toUnmodifiableList()));
        Map<Function, List<Function>> callers =
                targets.stream()
                        .collect(
                                Collectors.toMap(
                                        target -> target,
                                        target -> Functions.callers(target, monitor).toList(),
                                        (first, _) -> first,
                                        LinkedHashMap::new));
        List<Result<Call>> results =
                Decompilation.run(
                                currentProgram,
                                callers.values().stream().flatMap(List::stream).distinct().toList(),
                                selection.settings(),
                                decompiled -> Call.read(decompiled, callees),
                                monitor)
                        .entrySet()
                        .stream()
                        .<Result<Call>>flatMap(entry ->
                                switch (entry.getValue()) {
                                    case Result.Success(var found) -> found.stream();
                                    case Result.Failure(var cause) ->
                                            Stream.of(
                                                    new Result.Failure<>(
                                                            "%s at %s: %s"
                                                                    .formatted(
                                                                            entry.getKey()
                                                                                    .getName(true),
                                                                            entry.getKey()
                                                                                    .getEntryPoint(),
                                                                            cause)));
                                })
                        .toList();
        Map<Function, List<Call>> calls =
                results.stream()
                        .flatMap(Result::values)
                        .sorted(
                                Comparator.comparing(Call::caller, Functions.BY_ENTRY)
                                        .thenComparing(Call::address))
                        .collect(
                                Collectors.groupingBy(
                                        call -> call.callee().target(),
                                        Collectors.toUnmodifiableList()));
        var report =
                new Report(
                        currentProgram,
                        List.of(
                                new Report.Section(
                                        "CALLS",
                                        results.stream().flatMap(Result::values).count(),
                                        targets.stream()
                                                .flatMap(target -> rows(target, callers, calls))
                                                .toList()),
                                Report.Section.comments(
                                        "FAILED",
                                        results.stream().flatMap(Result::failures).toList())),
                        selection.arguments());
        println(report.write(selection.out()));
    }

    private Stream<Call.Callee> callees(Function target) {
        List<Function> direct = Stream.concat(Stream.of(target), Functions.thunks(target)).toList();
        return Stream.concat(
                direct.stream()
                        .map(function -> new Call.Callee(function, target, Optional.empty())),
                direct.stream()
                        .flatMap(function -> function.getCallingFunctions(monitor).stream())
                        .filter(MessageStubs::isStub)
                        .distinct()
                        .map(stub ->
                                new Call.Callee(
                                        stub,
                                        target,
                                        MessageStubs.selector(stub).or(() -> Optional.of("?")))));
    }

    private static Stream<String> rows(
            Function target,
            Map<Function, List<Function>> callers,
            Map<Function, List<Call>> calls) {
        String name = target.getName(true);
        List<Call> found = calls.getOrDefault(target, List.of());
        return Stream.concat(
                Stream.of(
                        Report.subdivider(name),
                        "// %s @ %s callers=%s calls=%s"
                                .formatted(
                                        name,
                                        target.getEntryPoint(),
                                        callers.getOrDefault(target, List.of()).size(),
                                        found.size())),
                found.stream().map(Call::row));
    }
}
