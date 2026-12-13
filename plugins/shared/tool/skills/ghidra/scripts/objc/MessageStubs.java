package objc;

import module java.base;

import ghidra.app.util.bin.format.objc.objc1.Objc1Constants;
import ghidra.app.util.bin.format.objc.objc2.Objc2Constants;
import ghidra.app.util.sourcelanguage.ObjcSourceLanguageSpecExtension;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeManager;
import ghidra.program.model.data.StringDataInstance;
import ghidra.program.model.lang.CompilerSpec;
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
import ghidra.util.exception.UsrException;

import headless.Fault;
import headless.Outcome;
import headless.Result;

import util.CollectionUtils;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class MessageStubs {
    private MessageStubs() {}

    public enum Status {
        RENAMED,
        UNCHANGED,
        UNRESOLVED,
        REJECTED
    }

    // --- [RECOGNITION]

    public static boolean isStub(Function function) {
        return function.getProgram().getMemory().getBlock(function.getEntryPoint())
                        instanceof MemoryBlock block
                && Objc2Constants.OBJC2_STUBS.equals(block.getName());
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

    public static Outcome<Status> rename(Function stub) {
        String row = stub.getEntryPoint() + " " + stub.getName(true);
        DataTypeManager types = stub.getProgram().getDataTypeManager();
        String convention =
                types.getCallingConvention(ObjcSourceLanguageSpecExtension.OBJC_MSGSEND_STUBS) == null
                        ? CompilerSpec.CALLING_CONVENTION_unknown
                        : ObjcSourceLanguageSpecExtension.OBJC_MSGSEND_STUBS;
        return switch (selector(stub)
                .map(selector -> Objc1Constants.OBJC_MSG_SEND + "$" + selector)
                .orElse(null)) {
            case null -> new Outcome<>(Status.UNRESOLVED, row);
            case String name
            when name.equals(stub.getName())
                    && convention.equals(stub.getCallingConventionName()) ->
                    new Outcome<>(Status.UNCHANGED, row);
            case String name ->
                    switch (Result.ofNullable(
                                    types.getDataType(Objc2Constants.CATEGORY_PATH, "ID"),
                                    () -> new Fault.Invalid(
                                            "Objective-C type",
                                            "ID",
                                            "is absent from the program's data types"))
                            .flatMap(id -> retype(stub, name, convention, id))) {
                        case Result.Success(var renamed) ->
                                new Outcome<>(Status.RENAMED, row + " -> " + renamed);
                        case Result.Failure(var faults) ->
                                new Outcome<>(
                                        Status.REJECTED,
                                        row
                                                + ": "
                                                + faults.stream()
                                                        .map(Fault::text)
                                                        .collect(Collectors.joining("; ")));
                    };
        };
    }

    private static Result<String> retype(
            Function stub, String name, String convention, DataType id) {
        Program program = stub.getProgram();
        return Result.attempt(
                () -> {
                    stub.updateFunction(
                            convention,
                            new ReturnParameterImpl(id, program),
                            List.of(new ParameterImpl("self", id, program)),
                            FunctionUpdateType.DYNAMIC_STORAGE_ALL_PARAMS,
                            true,
                            SourceType.ANALYSIS);
                    stub.setVarArgs(true);
                    stub.setName(name, SourceType.ANALYSIS);
                    return stub.getName(true);
                },
                UsrException.class);
    }
}
