package objc;

import module java.base;

import ghidra.app.util.bin.format.objc.objc1.Objc1Constants;
import ghidra.app.util.bin.format.objc.objc2.Objc2Constants;
import ghidra.app.util.sourcelanguage.ObjcSourceLanguageSpecExtension;
import ghidra.program.model.data.PointerDataType;
import ghidra.program.model.data.StringDataInstance;
import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Function.FunctionUpdateType;
import ghidra.program.model.listing.ParameterImpl;
import ghidra.program.model.listing.Program;
import ghidra.program.model.listing.ReturnParameterImpl;
import ghidra.program.model.mem.MemoryBlock;
import ghidra.program.model.symbol.Reference;
import ghidra.program.model.symbol.ReferenceManager;
import ghidra.program.model.symbol.SourceType;
import ghidra.util.exception.DuplicateNameException;
import ghidra.util.exception.InvalidInputException;

import headless.Result;

import util.CollectionUtils;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class MessageStubs {
    private MessageStubs() {}

    // --- [RECOGNITION]

    public static boolean isStub(Function function) {
        return Optional.ofNullable(
                        function.getProgram().getMemory().getBlock(function.getEntryPoint()))
                .map(MemoryBlock::getName)
                .filter(Objc2Constants.OBJC2_STUBS::equals)
                .isPresent();
    }

    public static Optional<String> selector(Function stub) {
        Program program = stub.getProgram();
        ReferenceManager references = program.getReferenceManager();
        return CollectionUtils.asStream(references.getReferenceSourceIterator(stub.getBody(), true))
                .map(references::getReferencesFrom)
                .flatMap(Arrays::stream)
                .map(Reference::getToAddress)
                .map(program.getListing()::getDataAt)
                .filter(Objects::nonNull)
                .filter(StringDataInstance::isString)
                .map(Data::getValue)
                .flatMap(value -> value instanceof String text ? Stream.of(text) : Stream.empty())
                .findFirst();
    }

    // --- [NAMING]

    public enum Status {
        RENAMED,
        UNCHANGED,
        UNRESOLVED,
        REJECTED
    }

    public record Renaming(Status status, String row) {}

    public static Renaming rename(Function stub) {
        String row = stub.getEntryPoint() + " " + stub.getName(true);
        return selector(stub)
                .map(selector -> Objc1Constants.OBJC_MSG_SEND + "$" + selector)
                .map(name ->
                        name.equals(stub.getName())
                                        && ObjcSourceLanguageSpecExtension.OBJC_MSGSEND_STUBS
                                                .equals(stub.getCallingConventionName())
                                ? new Renaming(Status.UNCHANGED, row)
                                : switch (retype(stub, name)) {
                                    case Result.Success(var renamed) ->
                                            new Renaming(Status.RENAMED, row + " -> " + renamed);
                                    case Result.Failure(var cause) ->
                                            new Renaming(Status.REJECTED, row + ": " + cause);
                                })
                .orElseGet(() -> new Renaming(Status.UNRESOLVED, row));
    }

    private static Result<String> retype(Function stub, String name) {
        Program program = stub.getProgram();
        try {
            stub.updateFunction(
                    ObjcSourceLanguageSpecExtension.OBJC_MSGSEND_STUBS,
                    new ReturnParameterImpl(PointerDataType.dataType, program),
                    List.of(new ParameterImpl("self", PointerDataType.dataType, program)),
                    FunctionUpdateType.DYNAMIC_STORAGE_ALL_PARAMS,
                    true,
                    SourceType.ANALYSIS);
            stub.setVarArgs(true);
            stub.setName(name, SourceType.ANALYSIS);
            return new Result.Success<>(stub.getName(true));
        } catch (DuplicateNameException | InvalidInputException exception) {
            return new Result.Failure<>(Result.cause(exception));
        }
    }
}
