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
import headless.Result;

import util.CollectionUtils;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class MessageStubs {

    // --- [CONSTRUCTION]

    private MessageStubs() {}

    // --- [RECOGNITION]

    public static boolean isStub(Function function) {
        return switch (function.getProgram().getMemory().getBlock(function.getEntryPoint())) {
            case null -> false;
            case MemoryBlock block -> Objects.equals(block.getName(), Objc2Constants.OBJC2_STUBS);
        };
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
                .filter(String.class::isInstance)
                .map(String.class::cast)
                .findFirst();
    }

    // --- [NAMING]

    public enum Status {
        RENAMED,
        TYPED,
        UNCHANGED,
        UNRESOLVED
    }

    public static Result<Result.Outcome<Status>> rename(Function stub) {
        String old = stub.getName(true);
        String row = stub.getEntryPoint() + " " + old;
        return selector(stub)
                .map(selector -> rename(stub, Objc1Constants.OBJC_MSG_SEND + "$" + selector))
                .orElseGet(() -> new Result.Success<>(Status.UNRESOLVED))
                .map(status ->
                        new Result.Outcome<>(
                                status,
                                status == Status.RENAMED ? row + " -> " + stub.getName(true) : row))
                .mapFaults(fault -> new Fault.AtAddress(stub.getEntryPoint(), old, fault));
    }

    private static Result<Status> rename(Function stub, String name) {
        Program program = stub.getProgram();
        DataTypeManager types = program.getDataTypeManager();
        DataType id = types.getDataType(Objc2Constants.CATEGORY_PATH, "ID");
        String convention =
                types.getCallingConvention(ObjcSourceLanguageSpecExtension.OBJC_MSGSEND_STUBS)
                                == null
                        ? CompilerSpec.CALLING_CONVENTION_unknown
                        : ObjcSourceLanguageSpecExtension.OBJC_MSGSEND_STUBS;
        boolean typed = id == null || convention.equals(stub.getCallingConventionName());
        boolean named = name.equals(stub.getName());
        Status status = named ? (typed ? Status.UNCHANGED : Status.TYPED) : Status.RENAMED;
        return Result.attempt(
                () -> {
                    if (!typed) {
                        stub.updateFunction(
                                convention,
                                new ReturnParameterImpl(id, program),
                                List.of(new ParameterImpl("self", id, program)),
                                FunctionUpdateType.DYNAMIC_STORAGE_ALL_PARAMS,
                                true,
                                SourceType.ANALYSIS);
                        stub.setVarArgs(true);
                    }
                    if (!named) {
                        stub.setName(name, SourceType.ANALYSIS);
                    }
                    return status;
                },
                UsrException.class);
    }
}
