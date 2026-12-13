package decompiler;

import module java.base;

import com.google.common.collect.Iterables;
import com.google.common.collect.Streams;

import ghidra.app.decompiler.ClangToken;
import ghidra.app.decompiler.ClangTypeToken;
import ghidra.app.decompiler.ClangVariableToken;
import ghidra.app.decompiler.DecompileResults;
import ghidra.program.database.data.DataTypeUtilities;
import ghidra.program.model.address.Address;
import ghidra.program.model.data.Composite;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.Enum;
import ghidra.program.model.data.TypeDef;
import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Program;
import ghidra.program.model.pcode.HighFunctionDBUtil;
import ghidra.program.model.pcode.HighLocal;
import ghidra.program.model.pcode.HighSymbol;
import ghidra.program.model.pcode.Varnode;

// --- [MODELS] --------------------------------------------------------------------------

public record Block(String body, List<Block.Global> globals, List<DataType> types) {
    public static final Comparator<Global> BY_ADDRESS = Comparator.comparing(Global::address);

    public record Global(Address address, String row) {}

    // --- [READING]

    public static Block read(DecompileResults results) {
        Program program = results.getFunction().getProgram();
        Iterable<ClangToken> tokens = () -> results.getCCodeMarkup().tokenIterator(true);
        return new Block(
                results.getDecompiledFunction().getC().strip(),
                Streams.stream(Iterables.filter(tokens, ClangVariableToken.class))
                        .flatMap(token -> global(program, token))
                        .collect(Collectors.toCollection(() -> new TreeSet<>(BY_ADDRESS)))
                        .stream()
                        .toList(),
                Streams.stream(Iterables.filter(tokens, ClangTypeToken.class))
                        .map(ClangTypeToken::getDataType)
                        .map(DataTypeUtilities::getBaseDataType)
                        .filter(type ->
                                type instanceof Composite
                                        || type instanceof Enum
                                        || type instanceof TypeDef)
                        .distinct()
                        .toList());
    }

    private static Stream<Global> global(Program program, ClangVariableToken token) {
        return Stream.concat(
                        Stream.ofNullable(token.getVarnode()).map(Varnode::getAddress),
                        Stream.ofNullable(token.getPcodeOp())
                                .filter(_ -> !(token.getHighVariable() instanceof HighLocal))
                                .map(op ->
                                        HighFunctionDBUtil.getSpacebaseReferenceAddress(
                                                program.getAddressFactory(), op)))
                .filter(Objects::nonNull)
                .filter(Address::isMemoryAddress)
                .limit(1)
                .map(address -> {
                    Optional<Data> data = Optional.ofNullable(program.getListing().getDataAt(address));
                    String declared =
                            "// %s %s %s"
                                    .formatted(
                                            address,
                                            Optional.ofNullable(
                                                            token.getHighSymbol(
                                                                    token.getClangFunction()
                                                                            .getHighFunction()))
                                                    .map(HighSymbol::getDataType)
                                                    .or(() -> data.map(Data::getDataType))
                                                    .orElse(DataType.DEFAULT)
                                                    .getDisplayName(),
                                            token.getText());
                    return new Global(
                            address,
                            data.map(Data::getDefaultValueRepresentation)
                                    .filter(Predicate.not(String::isEmpty))
                                    .map(value -> declared + " = " + value)
                                    .orElse(declared));
                });
    }
}
