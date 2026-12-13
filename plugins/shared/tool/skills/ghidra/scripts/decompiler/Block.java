package decompiler;

import module java.base;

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
import ghidra.program.model.pcode.HighFunction;
import ghidra.program.model.pcode.HighFunctionDBUtil;
import ghidra.program.model.pcode.HighLocal;
import ghidra.program.model.pcode.HighSymbol;
import ghidra.program.model.pcode.Varnode;

// --- [MODELS] --------------------------------------------------------------------------

public record Block(String body, List<Block.Global> globals, List<DataType> types) {
    public record Global(Address address, String name, Optional<DataType> declared, Optional<Data> data) {
        public static final Comparator<Global> BY_ADDRESS = Comparator.comparing(Global::address);

        public String row() {
            String row =
                    "// %s %s %s"
                            .formatted(
                                    address,
                                    declared.or(() -> data.map(Data::getDataType))
                                            .orElse(DataType.DEFAULT)
                                            .getDisplayName(),
                                    name);
            return data.map(Data::getDefaultValueRepresentation)
                    .filter(Predicate.not(String::isEmpty))
                    .map(value -> row + " = " + value)
                    .orElse(row);
        }
    }

    // --- [READING]

    public static Block read(DecompileResults results) {
        Program program = results.getFunction().getProgram();
        HighFunction high = results.getHighFunction();
        return Streams.stream(results.getCCodeMarkup().tokenIterator(true))
                .collect(
                        Collectors.teeing(
                                Collectors.flatMapping(
                                        token ->
                                                switch (token) {
                                                    case ClangVariableToken variable ->
                                                            global(program, high, variable).stream();
                                                    case ClangToken _ -> Stream.<Global>empty();
                                                },
                                        Collectors.toUnmodifiableList()),
                                Collectors.flatMapping(
                                        token ->
                                                switch (token) {
                                                    case ClangTypeToken type ->
                                                            Stream.of(
                                                                    DataTypeUtilities.getBaseDataType(
                                                                            type.getDataType()));
                                                    case ClangToken _ -> Stream.<DataType>empty();
                                                },
                                        Collectors.filtering(
                                                base ->
                                                        base instanceof Composite
                                                                || base instanceof Enum
                                                                || base instanceof TypeDef,
                                                Collectors.toUnmodifiableList())),
                                (globals, types) ->
                                        new Block(
                                                results.getDecompiledFunction().getC().strip(),
                                                globals,
                                                types)));
    }

    private static Optional<Global> global(
            Program program, HighFunction high, ClangVariableToken token) {
        return Stream.concat(
                        Stream.ofNullable(token.getVarnode()).map(Varnode::getAddress),
                        token.getHighVariable() instanceof HighLocal
                                ? Stream.<Address>empty()
                                : Stream.ofNullable(token.getPcodeOp())
                                        .map(op ->
                                                HighFunctionDBUtil.getSpacebaseReferenceAddress(
                                                        program.getAddressFactory(), op)))
                .filter(Objects::nonNull)
                .filter(Address::isMemoryAddress)
                .findFirst()
                .map(address ->
                        new Global(
                                address,
                                token.getText(),
                                Optional.ofNullable(token.getHighSymbol(high))
                                        .map(HighSymbol::getDataType),
                                Optional.ofNullable(program.getListing().getDataAt(address))));
    }
}
