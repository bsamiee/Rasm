import module java.base;

import com.google.common.collect.ImmutableListMultimap;
import com.google.common.collect.ImmutableSetMultimap;
import com.google.common.collect.Iterators;
import com.google.common.collect.Streams;

import ghidra.app.decompiler.ClangBreak;
import ghidra.app.decompiler.ClangFuncNameToken;
import ghidra.app.decompiler.ClangSyntaxToken;
import ghidra.app.decompiler.ClangToken;
import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;

import headless.Arguments;
import headless.Functions;
import headless.Report;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class CallSites extends GhidraScript {

    // --- [CALLS]

    record Callee(Function function, Function target, Optional<String> selector) {}

    record Call(Callee callee, Function caller, Address address, String arguments) {
        static Report.Result<Call> of(Callee callee, Function caller, ClangFuncNameToken name) {
            Address address = name.getPcodeOp().getSeqnum().getTarget();
            return Streams.stream(Iterators.filter(name.iterator(true), ClangSyntaxToken.class))
                    .filter(token -> token.getOpen() >= 0)
                    .findFirst()
                    .<Report.Result<Call>>map(open ->
                            new Report.Success<>(
                                    new Call(callee, caller, address, arguments(name, open))))
                    .orElseGet(() ->
                            new Report.Failure<>(
                                    "%s at %s: call to `%s` holds no argument list"
                                            .formatted(
                                                    caller.getName(true),
                                                    address,
                                                    callee.function().getName(true))));
        }

        private static String arguments(ClangFuncNameToken name, ClangSyntaxToken open) {
            List<ClangToken> tokens =
                    Streams.stream(open.iterator(true))
                            .skip(1)
                            .takeWhile(token ->
                                    !(token instanceof ClangSyntaxToken close
                                            && close.getClose() == open.getOpen()))
                            .toList();
            IntStream commas =
                    IntStream.range(0, tokens.size())
                            .filter(index -> Objects.equals(tokens.get(index).getText(), ","))
                            .filter(index -> name.Parent().equals(tokens.get(index).Parent()));
            return Streams.concat(IntStream.of(-1), commas, IntStream.of(tokens.size()))
                    .boxed()
                    .gather(Gatherers.windowSliding(2))
                    .map(cut ->
                            tokens.subList(cut.getFirst() + 1, cut.getLast()).stream()
                                    .map(token ->
                                            token instanceof ClangBreak ? " " : token.getText())
                                    .collect(Collectors.joining())
                                    .strip())
                    .collect(Collectors.joining(","));
        }

        String row() {
            return "%s %s: %s"
                    .formatted(
                            address,
                            caller.getName(true),
                            callee.selector()
                                    .map(selector -> "$%s %s".formatted(selector, arguments))
                                    .orElse(arguments));
        }
    }

    // --- [EXECUTION]

    @Override
    public void run() throws Exception {
        Arguments.Request request =
                Arguments.parse(
                        getScriptName(),
                        EnumSet.of(Arguments.Setting.TIMEOUT, Arguments.Setting.PAYLOAD),
                        currentProgram,
                        getScriptArgs());
        List<Function> targets =
                request.seeds().stream().map(Functions::thunked).distinct().toList();
        ImmutableListMultimap<Address, Callee> callees =
                targets.stream()
                        .flatMap(target -> {
                            List<Function> direct =
                                    Stream.concat(Stream.of(target), Functions.thunks(target))
                                            .toList();
                            return Stream.concat(
                                    direct.stream()
                                            .map(function ->
                                                    new Callee(function, target, Optional.empty())),
                                    direct.stream()
                                            .map(function -> function.getCallingFunctions(monitor))
                                            .flatMap(Set::stream)
                                            .filter(Functions::isStub)
                                            .distinct()
                                            .map(stub ->
                                                    new Callee(
                                                            stub,
                                                            target,
                                                            Functions.selector(stub)
                                                                    .or(() -> Optional.of("?")))));
                        })
                        .collect(
                                ImmutableListMultimap.toImmutableListMultimap(
                                        callee -> callee.function().getEntryPoint(),
                                        callee -> callee));
        ImmutableSetMultimap<Function, Function> callers =
                targets.stream()
                        .collect(
                                ImmutableSetMultimap.flatteningToImmutableSetMultimap(
                                        target -> target,
                                        target -> Functions.callers(target, monitor)));
        List<Report.Result<Call>> results =
                Functions.decompile(
                                currentProgram,
                                callers.values().stream().distinct().toList(),
                                request.settings(),
                                decompiled ->
                                        Streams.stream(
                                                        Iterators.filter(
                                                                decompiled
                                                                        .getCCodeMarkup()
                                                                        .tokenIterator(true),
                                                                ClangFuncNameToken.class))
                                                .flatMap(name ->
                                                        Stream.ofNullable(name.getPcodeOp())
                                                                .map(op ->
                                                                        op.getInput(0).getAddress())
                                                                .map(callees::get)
                                                                .flatMap(List::stream)
                                                                .map(callee ->
                                                                        Call.of(
                                                                                callee,
                                                                                decompiled
                                                                                        .getFunction(),
                                                                                name)))
                                                .toList(),
                                monitor)
                        .entrySet()
                        .stream()
                        .<Report.Result<Call>>flatMap(entry ->
                                switch (entry.getValue()) {
                                    case Report.Success(var found) -> found.stream();
                                    case Report.Failure(var cause) ->
                                            Stream.of(
                                                    new Report.Failure<>(
                                                            "%s at %s: %s"
                                                                    .formatted(
                                                                            entry.getKey()
                                                                                    .getName(true),
                                                                            entry.getKey()
                                                                                    .getEntryPoint(),
                                                                            cause)));
                                })
                        .toList();
        ImmutableListMultimap<Function, Call> calls =
                results.stream()
                        .flatMap(Report.Result::values)
                        .sorted(
                                Comparator.comparing(Call::caller, Functions.BY_ENTRY)
                                        .thenComparing(Call::address))
                        .collect(
                                ImmutableListMultimap.toImmutableListMultimap(
                                        call -> call.callee().target(), call -> call));
        var sections =
                List.of(
                        new Report.Section(
                                "CALLS",
                                calls.size(),
                                targets.stream()
                                        .flatMap(target -> {
                                            String name = target.getName(true);
                                            return Stream.concat(
                                                    Stream.of(
                                                            Report.subdivider(name),
                                                            "// %s @ %s callers=%s calls=%s"
                                                                    .formatted(
                                                                            name,
                                                                            target.getEntryPoint(),
                                                                            callers.get(target)
                                                                                    .size(),
                                                                            calls.get(target)
                                                                                    .size())),
                                                    calls.get(target).stream().map(Call::row));
                                        })
                                        .toList()),
                        Report.Section.comments(
                                "FAILED",
                                results.stream().flatMap(Report.Result::failures).toList()));
        println(Report.write(request.out(), currentProgram, sections, request.arguments()));
    }
}
