package decompiler;

import module java.base;

import com.google.common.collect.Iterators;
import com.google.common.collect.Streams;

import ghidra.app.decompiler.ClangBreak;
import ghidra.app.decompiler.ClangFuncNameToken;
import ghidra.app.decompiler.ClangSyntaxToken;
import ghidra.app.decompiler.ClangToken;
import ghidra.app.decompiler.DecompileResults;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;

import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public record Call(Call.Callee callee, Function caller, Address address, String arguments) {
    public record Callee(Function function, Function target, Optional<String> selector) {}

    // --- [READING]

    public static List<Result<Call>> read(
            DecompileResults results, Map<Address, List<Callee>> callees) {
        Function caller = results.getFunction();
        return Streams.stream(
                        Iterators.filter(
                                results.getCCodeMarkup().tokenIterator(true),
                                ClangFuncNameToken.class))
                .flatMap(name ->
                        Stream.ofNullable(name.getPcodeOp())
                                .map(op -> op.getInput(0).getAddress())
                                .flatMap(target -> callees.getOrDefault(target, List.of()).stream())
                                .map(callee -> of(callee, caller, name)))
                .toList();
    }

    private static Result<Call> of(Callee callee, Function caller, ClangFuncNameToken name) {
        Address address = name.getPcodeOp().getSeqnum().getTarget();
        return Streams.stream(Iterators.filter(name.iterator(true), ClangSyntaxToken.class))
                .filter(token -> token.getOpen() >= 0)
                .findFirst()
                .<Result<Call>>map(open ->
                        new Result.Success<>(
                                new Call(callee, caller, address, arguments(name, open))))
                .orElseGet(() ->
                        new Result.Failure<>(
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
                        .filter(index -> ",".equals(tokens.get(index).getText()))
                        .filter(index -> name.Parent().equals(tokens.get(index).Parent()));
        return IntStream.concat(
                        IntStream.concat(IntStream.of(-1), commas), IntStream.of(tokens.size()))
                .boxed()
                .gather(Gatherers.windowSliding(2))
                .map(cut ->
                        tokens.subList(cut.getFirst() + 1, cut.getLast()).stream()
                                .map(token -> token instanceof ClangBreak ? " " : token.getText())
                                .collect(Collectors.joining())
                                .strip())
                .collect(Collectors.joining(","));
    }

    // --- [ROWS]

    public String row() {
        return "%s %s: %s"
                .formatted(
                        address,
                        caller.getName(true),
                        callee.selector()
                                .map(selector -> "$%s %s".formatted(selector, arguments))
                                .orElse(arguments));
    }
}
