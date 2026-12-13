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
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.program.model.pcode.HighFunction;
import ghidra.program.model.pcode.HighFunctionDBUtil;
import ghidra.program.model.pcode.HighLocal;
import ghidra.program.model.pcode.HighSymbol;
import ghidra.program.model.pcode.Varnode;

// --- [MODELS] --------------------------------------------------------------------------

public record Block(
        Function function, String body, List<Block.Global> globals, List<DataType> types) {
    public record Global(Address address, String name, DataType type, Optional<String> value) {
        public String row() {
            String row = "// %s %s %s".formatted(address, type.getDisplayName(), name);
            return value.map(text -> row + " = " + text).orElse(row);
        }
    }

    // --- [READING]

    public static Block read(DecompileResults results) {
        HighFunction high = results.getHighFunction();
        return Streams.stream(results.getCCodeMarkup().tokenIterator(true))
                .collect(
                        Collectors.teeing(
                                Collectors.flatMapping(
                                        token -> global(high, token),
                                        Collectors.toUnmodifiableList()),
                                Collectors.flatMapping(
                                        Block::declared, Collectors.toUnmodifiableList()),
                                (globals, types) ->
                                        new Block(
                                                results.getFunction(),
                                                results.getDecompiledFunction().getC().strip(),
                                                globals,
                                                types)));
    }

    private static Stream<DataType> declared(ClangToken token) {
        return token instanceof ClangTypeToken named
                        && DataTypeUtilities.getBaseDataType(named.getDataType())
                                instanceof DataType base
                        && (base instanceof Composite
                                || base instanceof Enum
                                || base instanceof TypeDef)
                ? Stream.of(base)
                : Stream.empty();
    }

    private static Stream<Global> global(HighFunction high, ClangToken token) {
        return token instanceof ClangVariableToken variable
                ? address(high, variable).map(address -> global(high, variable, address)).stream()
                : Stream.empty();
    }

    private static Optional<Address> address(HighFunction high, ClangVariableToken token) {
        return Optional.ofNullable(token.getVarnode())
                .map(Varnode::getAddress)
                .filter(Address::isMemoryAddress)
                .or(() -> spacebase(high, token).filter(Address::isMemoryAddress));
    }

    private static Optional<Address> spacebase(HighFunction high, ClangVariableToken token) {
        return token.getHighVariable() instanceof HighLocal
                ? Optional.empty()
                : Optional.ofNullable(
                        HighFunctionDBUtil.getSpacebaseReferenceAddress(
                                high.getAddressFactory(), token.getPcodeOp()));
    }

    private static Global global(HighFunction high, ClangVariableToken token, Address address) {
        Program program = high.getFunction().getProgram();
        Optional<Data> data = Optional.ofNullable(program.getListing().getDataAt(address));
        return new Global(
                address,
                token.getText(),
                Optional.ofNullable(token.getHighSymbol(high))
                        .map(HighSymbol::getDataType)
                        .or(() -> data.map(Data::getDataType))
                        .orElse(DataType.DEFAULT),
                data.map(Data::getDefaultValueRepresentation)
                        .filter(Predicate.not(String::isEmpty)));
    }
}
