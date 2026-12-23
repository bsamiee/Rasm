package decompilation;

import module java.base;

import com.google.common.collect.Iterators;
import com.google.common.collect.ListMultimap;
import com.google.common.collect.Streams;

import ghidra.app.decompiler.ClangBreak;
import ghidra.app.decompiler.ClangFuncNameToken;
import ghidra.app.decompiler.ClangSyntaxToken;
import ghidra.app.decompiler.DecompileResults;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;

import headless.Fault;
import headless.Result;

// --- [TYPES] ---------------------------------------------------------------------------

public record Call(Call.Callee callee, Function caller, Address address, String arguments) {

    // --- [CALLEES]

    public sealed interface Callee {
        record Direct(Function function, Function target) implements Callee {}

        record Stub(Function function, Function target, Optional<String> selector)
                implements Callee {}

        Function function();

        Function target();
    }

    // --- [READING]

    public static List<Result<Call>> read(
            DecompileResults results, ListMultimap<Address, Callee> callees) {
        Function caller = results.getFunction();
        return Streams.stream(
                        Iterators.filter(
                                results.getCCodeMarkup().tokenIterator(true),
                                ClangFuncNameToken.class))
                .filter(name -> name.getPcodeOp() != null)
                .flatMap(name ->
                        callees.get(name.getPcodeOp().getInput(0).getAddress()).stream()
                                .map(callee -> of(callee, caller, name)))
                .toList();
    }

    private static Result<Call> of(Callee callee, Function caller, ClangFuncNameToken name) {
        Address address = name.getPcodeOp().getSeqnum().getTarget();
        var absent =
                new Fault.Invalid(
                        "Call to", callee.function().getName(true), "holds no argument list");
        return Result.of(
                        Streams.stream(
                                        Iterators.filter(
                                                name.iterator(true), ClangSyntaxToken.class))
                                .filter(token -> token.getOpen() >= 0)
                                .findFirst(),
                        new Fault.AtAddress(address, caller.getName(true), absent))
                .map(open -> new Call(callee, caller, address, arguments(open)));
    }

    private static String arguments(ClangSyntaxToken open) {
        return Streams.stream(open.iterator(true))
                .skip(1)
                .takeWhile(token ->
                        !(token instanceof ClangSyntaxToken close
                                && close.getClose() == open.getOpen()))
                .map(token -> token instanceof ClangBreak ? " " : token.getText())
                .collect(Collectors.joining());
    }

    // --- [ROWS]

    public String row() {
        String row = "%s %s: ".formatted(address, caller.getName(true));
        return switch (callee) {
            case Callee.Direct _ -> row + arguments;
            case Callee.Stub(var _, var _, var selector) ->
                    "%s$%s %s".formatted(row, selector.orElse("?"), arguments);
        };
    }
}
