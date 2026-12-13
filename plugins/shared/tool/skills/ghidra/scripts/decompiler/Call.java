package decompiler;

import module java.base;

import com.google.common.collect.Iterators;
import com.google.common.collect.ListMultimap;
import com.google.common.collect.Streams;

import ghidra.app.decompiler.ClangBreak;
import ghidra.app.decompiler.ClangFuncNameToken;
import ghidra.app.decompiler.ClangSyntaxToken;
import ghidra.app.decompiler.ClangToken;
import ghidra.app.decompiler.DecompileResults;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;
import ghidra.program.model.pcode.PcodeOp;

import headless.Fault;
import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public record Call(Call.Callee callee, Function caller, Address address, String arguments) {
    public sealed interface Callee {
        Function function();

        Function target();

        record Direct(Function function, Function target) implements Callee {}

        record Stub(Function function, Function target, Optional<String> selector)
                implements Callee {}
    }

    // --- [READING]

    public static List<Result<Call>> read(
            DecompileResults results, ListMultimap<Address, Callee> callees) {
        Function caller = results.getFunction();
        return Streams.stream(
                        Iterators.filter(
                                results.getCCodeMarkup().tokenIterator(true),
                                ClangFuncNameToken.class))
                .flatMap(name ->
                        Stream.ofNullable(name.getPcodeOp())
                                .flatMap(op ->
                                        callees.get(op.getInput(0).getAddress()).stream()
                                                .map(callee -> of(callee, caller, name, op))))
                .toList();
    }

    private static Result<Call> of(
            Callee callee, Function caller, ClangFuncNameToken name, PcodeOp op) {
        Address address = op.getSeqnum().getTarget();
        return Result.of(
                        Streams.stream(Iterators.filter(name.iterator(true), ClangSyntaxToken.class))
                                .filter(token -> token.getOpen() >= 0)
                                .findFirst(),
                        () -> new Fault.AtAddress(
                                address,
                                caller.getName(true),
                                new Fault.Invalid(
                                        "Call to",
                                        callee.function().getName(true),
                                        "holds no argument list")))
                .map(open -> new Call(callee, caller, address, arguments(name, open)));
    }

    private static String arguments(ClangFuncNameToken name, ClangSyntaxToken open) {
        return Streams.stream(open.iterator(true))
                .skip(1)
                .takeWhile(token ->
                        !(token instanceof ClangSyntaxToken close
                                && close.getClose() == open.getOpen()))
                .gather(
                        Gatherer.<ClangToken, StringBuilder, String>ofSequential(
                                StringBuilder::new,
                                Gatherer.Integrator.ofGreedy((text, token, sink) ->
                                        switch (token) {
                                            case ClangToken comma
                                            when ",".equals(comma.getText())
                                                    && name.Parent().equals(comma.Parent()) -> {
                                                String argument = text.toString().strip();
                                                text.setLength(0);
                                                yield sink.push(argument);
                                            }
                                            case ClangBreak _ -> {
                                                text.append(' ');
                                                yield true;
                                            }
                                            case ClangToken other -> {
                                                text.append(other.getText());
                                                yield true;
                                            }
                                        }),
                                (text, sink) -> sink.push(text.toString().strip())))
                .collect(Collectors.joining(","));
    }

    // --- [ROWS]

    public String row() {
        return "%s %s: %s"
                .formatted(
                        address,
                        caller.getName(true),
                        switch (callee) {
                            case Callee.Direct _ -> arguments;
                            case Callee.Stub(var _, var _, var selector) ->
                                    "$%s %s".formatted(selector.orElse("?"), arguments);
                        });
    }
}
