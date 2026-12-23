package annotation;

import module java.base;

import ghidra.app.cmd.function.ApplyFunctionSignatureCmd;
import ghidra.app.cmd.function.CreateFunctionCmd;
import ghidra.app.cmd.function.FunctionRenameOption;
import ghidra.app.util.NamespaceUtils;
import ghidra.app.util.cparser.C.CParserUtils;
import ghidra.app.util.cparser.C.ParseException;
import ghidra.app.util.cparser.C.TokenMgrError;
import ghidra.program.model.address.Address;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeConflictHandler;
import ghidra.program.model.data.DataTypeManager;
import ghidra.program.model.data.FunctionDefinitionDataType;
import ghidra.program.model.listing.CommentType;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.program.model.listing.Variable;
import ghidra.program.model.pcode.HighFunctionDBUtil;
import ghidra.program.model.pcode.HighSymbol;
import ghidra.program.model.pcode.LocalSymbolMap;
import ghidra.program.model.symbol.Namespace;
import ghidra.program.model.symbol.SourceType;
import ghidra.program.model.symbol.Symbol;
import ghidra.program.model.symbol.SymbolType;
import ghidra.util.data.DataTypeParser;
import ghidra.util.data.DataTypeParser.AllowedDataTypes;
import ghidra.util.exception.InvalidInputException;
import ghidra.util.exception.UsrException;

import headless.Fault;
import headless.Result;
import headless.Result.Outcome;
import headless.Script;

// --- [TYPES] ---------------------------------------------------------------------------

public final class Edits {

    // --- [STATUSES]

    public enum Status {
        NAMED,
        LABELED,
        TYPED,
        REMOVED,
        RENAMED;

        private Result<Outcome<Status>> of(Address address, Result<String> result) {
            return result.<Outcome<Status>>map(text -> new Outcome<>(this, address + " " + text))
                    .mapFaults(fault ->
                            new Fault.AtAddress(address, name().toLowerCase(Locale.ROOT), fault));
        }
    }

    // --- [CONSTRUCTION]

    private final Program program;
    private final DataTypeParser parser;

    public Edits(Program program) {
        DataTypeManager types = program.getDataTypeManager();
        this.program = program;
        this.parser = new DataTypeParser(types, types, null, AllowedDataTypes.ALL);
    }

    // --- [SYMBOLS]

    public Result<Outcome<Status>> name(Row row) {
        return switch (row) {
            case Row.Label label ->
                    Status.LABELED.of(
                            label.address(),
                            Result.attempt(() -> place(label), UsrException.class));
            case Row.Procedure procedure ->
                    Status.NAMED.of(
                            procedure.address(),
                            Result.attempt(() -> place(procedure), UsrException.class));
        };
    }

    private String place(Row.Label row) throws UsrException {
        Symbol label =
                program.getSymbolTable()
                        .createLabel(
                                row.address(), row.name(), namespace(row), SourceType.USER_DEFINED);
        label.setPrimary();
        row.comment()
                .ifPresent(text ->
                        program.getListing().setComment(row.address(), CommentType.PLATE, text));
        return label.getName(true);
    }

    private String place(Row.Procedure row) throws UsrException {
        Function function =
                switch (program.getFunctionManager().getFunctionAt(row.address())) {
                    case null -> create(row.address());
                    case Function found -> found;
                };
        Symbol symbol = function.getSymbol();
        symbol.setNameAndNamespace(
                row.name().orElseGet(symbol::getName),
                row.namespace().isPresent() ? namespace(row) : function.getParentNamespace(),
                row.name().isPresent() ? SourceType.USER_DEFINED : symbol.getSource());
        row.comment().ifPresent(function::setComment);
        return function.getName(true);
    }

    private Function create(Address address) throws InvalidInputException {
        var command = new CreateFunctionCmd(address);
        command.applyTo(program, Script.MONITOR.get());
        return Optional.ofNullable(command.getFunction())
                .orElseThrow(
                        () -> new InvalidInputException("No function starts or disassembles here"));
    }

    private Namespace namespace(Row row) throws UsrException {
        Namespace created =
                NamespaceUtils.createNamespaceHierarchy(
                        row.namespace().orElse(null), null, program, SourceType.USER_DEFINED);
        return created.getSymbol().getSymbolType().equals(SymbolType.NAMESPACE)
                ? NamespaceUtils.convertNamespaceToClass(created)
                : created;
    }

    // --- [SIGNATURES]

    public Stream<Result<Outcome<Status>>> type(Function function, Row.Procedure row) {
        Address address = row.address();
        return Stream.concat(
                row.prototype().stream()
                        .map(prototype -> Status.TYPED.of(address, typed(function, prototype))),
                row.locals(Row.Removal.class)
                        .flatMap(removal -> removed(function, removal))
                        .map(result -> Status.REMOVED.of(address, result)));
    }

    private Result<String> typed(Function function, String prototype) {
        String spaced = prototype.replace("*", "* ");
        return Result.<FunctionDefinitionDataType>attempt(
                        () -> CParserUtils.parseSignature(null, program, spaced, false),
                        ParseException.class,
                        TokenMgrError.class)
                .flatMap(parsed ->
                        Result.ofNullable(parsed, new Fault.Refused("holds no function name")))
                .mapFaults(fault -> new Fault.Within("Prototype", prototype, fault))
                .flatMap(definition -> apply(function, definition));
    }

    private Result<String> apply(Function function, FunctionDefinitionDataType definition) {
        var command =
                new ApplyFunctionSignatureCmd(
                        function.getEntryPoint(),
                        definition,
                        SourceType.USER_DEFINED,
                        false,
                        false,
                        DataTypeConflictHandler.DEFAULT_HANDLER,
                        FunctionRenameOption.NO_CHANGE);
        return command.applyTo(program, Script.MONITOR.get())
                ? new Result.Success<>(function.getPrototypeString(true, false))
                : new Result.Failure<>(new Fault.Refused(command.getStatusMsg()));
    }

    // --- [LOCALS]

    private static Stream<Result<String>> removed(Function function, Row.Removal removal) {
        var matched =
                List.of(
                        function.getLocalVariables(
                                variable -> removal.matcher().test(variable.getName())));
        List<String> names = matched.stream().map(Variable::getName).toList();
        matched.forEach(function::removeVariable);
        return names.isEmpty()
                ? Stream.of(
                        new Result.Failure<>(
                                new Fault.Invalid(
                                        "Local", removal.local(), "matches no stored local")))
                : names.stream().map(Result.Success::new);
    }

    public Result<Outcome<Status>> rename(LocalSymbolMap symbols, Row.Rename rename) {
        var symbol =
                Result.ofNullable(
                        symbols.getNameToSymbolMap().get(rename.local()),
                        new Fault.Invalid("Local", rename.local(), "matches no decompiled local"));
        Result<Optional<DataType>> type =
                Result.traverse(
                        rename.type(),
                        text -> Result.attempt(() -> parser.parse(text), UsrException.class));
        Result<String> renamed =
                symbol.zip(type, (found, parsed) -> update(found, parsed, rename))
                        .flatMap(updated -> updated);
        Address entry = symbols.getHighFunction().getFunction().getEntryPoint();
        return Status.RENAMED.of(entry, renamed);
    }

    private static Result<String> update(
            HighSymbol symbol, Optional<DataType> type, Row.Rename rename) {
        return Result.attempt(
                () -> {
                    HighFunctionDBUtil.updateDBVariable(
                            symbol, rename.name(), type.orElse(null), SourceType.USER_DEFINED);
                    return rename.text();
                },
                UsrException.class);
    }
}
