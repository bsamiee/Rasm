package annotation;

import module java.base;

import ghidra.app.cmd.function.ApplyFunctionSignatureCmd;
import ghidra.app.cmd.function.FunctionRenameOption;
import ghidra.app.util.NamespaceUtils;
import ghidra.app.util.cparser.C.CParserUtils;
import ghidra.app.util.cparser.C.ParseException;
import ghidra.app.util.cparser.C.TokenMgrError;
import ghidra.program.flatapi.FlatProgramAPI;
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
import ghidra.program.model.symbol.Namespace;
import ghidra.program.model.symbol.SourceType;
import ghidra.program.model.symbol.Symbol;
import ghidra.program.model.symbol.SymbolType;
import ghidra.util.data.DataTypeParser;
import ghidra.util.data.DataTypeParser.AllowedDataTypes;
import ghidra.util.exception.InvalidInputException;
import ghidra.util.exception.UsrException;

import headless.Fault;
import headless.Outcome;
import headless.Result;
import headless.Script;

// --- [SERVICES] ------------------------------------------------------------------------

public final class Edits {
    private final Program program;
    private final DataTypeParser parser;

    public Edits(Program program) {
        DataTypeManager types = program.getDataTypeManager();
        this.program = program;
        this.parser = new DataTypeParser(types, types, null, AllowedDataTypes.ALL);
    }

    public enum Status {
        NAMED,
        LABELED,
        TYPED,
        REMOVED,
        RENAMED,
        REJECTED;

        private final String step = name().toLowerCase(Locale.ROOT);

        Stream<Outcome<Status>> of(Address address, Result<String> result) {
            return switch (result) {
                case Result.Success(var text) -> Stream.of(new Outcome<>(this, address + " " + text));
                case Result.Failure(var faults) ->
                        faults.stream()
                                .map(fault ->
                                        new Outcome<>(
                                                REJECTED, new Fault.AtAddress(address, step, fault).text()));
            };
        }
    }

    // --- [NAMES]

    public Stream<Outcome<Status>> name(Row row) {
        Result<Namespace> namespace =
                Result.attempt(
                        () -> {
                            Namespace created =
                                    NamespaceUtils.createNamespaceHierarchy(
                                            row.namespace().orElse(null),
                                            null,
                                            program,
                                            SourceType.USER_DEFINED);
                            return created.getSymbol().getSymbolType().equals(SymbolType.NAMESPACE)
                                    ? NamespaceUtils.convertNamespaceToClass(created)
                                    : created;
                        },
                        UsrException.class);
        return switch (row) {
            case Row.Label label ->
                    Status.LABELED.of(
                            label.address(),
                            namespace.flatMap(parent ->
                                    Result.attempt(() -> label(label, parent), UsrException.class)));
            case Row.Procedure procedure ->
                    Status.NAMED.of(
                            procedure.address(),
                            namespace.flatMap(parent ->
                                    Result.attempt(() -> function(procedure, parent), UsrException.class)));
        };
    }

    private String label(Row.Label row, Namespace namespace) throws InvalidInputException {
        Symbol label =
                program.getSymbolTable()
                        .createLabel(row.address(), row.name(), namespace, SourceType.USER_DEFINED);
        label.setPrimary();
        row.comment()
                .ifPresent(text ->
                        program.getListing().setComment(row.address(), CommentType.PLATE, text));
        return label.getName(true);
    }

    private String function(Row.Procedure row, Namespace namespace) throws UsrException {
        Function function =
                Optional.ofNullable(program.getFunctionManager().getFunctionAt(row.address()))
                        .or(() ->
                                Optional.ofNullable(
                                        new FlatProgramAPI(program, Script.MONITOR.get())
                                                .createFunction(row.address(), null)))
                        .orElseThrow(() ->
                                new InvalidInputException("No function starts or disassembles here"));
        if (row.namespace().isPresent()) {
            function.setParentNamespace(namespace);
        }
        if (row.name().orElse(null) instanceof String name) {
            function.setName(name, SourceType.USER_DEFINED);
        }
        row.comment().ifPresent(function::setComment);
        return function.getName(true);
    }

    // --- [PROTOTYPES]

    public Stream<Outcome<Status>> type(Row.Procedure row) {
        return Stream.ofNullable(program.getFunctionManager().getFunctionAt(row.address()))
                .flatMap(function ->
                        row.prototype().stream()
                                .flatMap(prototype ->
                                        Status.TYPED.of(row.address(), typed(function, prototype))));
    }

    private Result<String> typed(Function function, String prototype) {
        return Result.<FunctionDefinitionDataType>attempt(
                        () -> CParserUtils.parseSignature(
                                null, program, prototype.replace("*", "* "), false),
                        ParseException.class,
                        TokenMgrError.class)
                .flatMap(definition ->
                        Result.ofNullable(
                                definition,
                                () -> new Fault.Refused("holds no function name")))
                .mapFaults(fault -> new Fault.Within("Prototype", prototype, fault))
                .flatMap(definition -> {
                    var command =
                            new ApplyFunctionSignatureCmd(
                                    function.getEntryPoint(),
                                    definition,
                                    SourceType.USER_DEFINED,
                                    false,
                                    false,
                                    DataTypeConflictHandler.DEFAULT_HANDLER,
                                    FunctionRenameOption.NO_CHANGE);
                    return Result.cond(
                            command.applyTo(program, Script.MONITOR.get()),
                            () -> function.getPrototypeString(true, false),
                            () -> new Fault.Refused(command.getStatusMsg()));
                });
    }

    // --- [LOCALS]

    public Stream<Outcome<Status>> remove(Row.Procedure row) {
        return Stream.ofNullable(program.getFunctionManager().getFunctionAt(row.address()))
                .flatMap(function ->
                        row.removals()
                                .flatMap(removal -> removed(function, removal))
                                .flatMap(result -> Status.REMOVED.of(row.address(), result)));
    }

    private static Stream<Result<String>> removed(Function function, Local.Removal removal) {
        List<Variable> matched =
                List.of(
                        function.getLocalVariables(variable ->
                                removal.matcher().test(variable.getName())));
        matched.forEach(function::removeVariable);
        return matched.isEmpty()
                ? Stream.of(
                        new Result.Failure<>(
                                new Fault.Invalid("Local", removal.local(), "matches no stored local")))
                : matched.stream().<Result<String>>map(variable -> new Result.Success<>(variable.getName()));
    }

    public Stream<Outcome<Status>> rename(Row.Procedure row, Result<Map<String, HighSymbol>> symbols) {
        return row.renames()
                .flatMap(rename ->
                        Status.RENAMED.of(
                                row.address(),
                                symbols.flatMap(found ->
                                                Result.ofNullable(
                                                        found.get(rename.local()),
                                                        () -> new Fault.Invalid(
                                                                "Local",
                                                                rename.local(),
                                                                "matches no decompiled local")))
                                        .flatMap(symbol -> retype(symbol, rename))));
    }

    private Result<String> retype(HighSymbol symbol, Local.Rename rename) {
        Result<Optional<DataType>> type =
                rename.type()
                        .map(text ->
                                Result.attempt(() -> parser.parse(text), UsrException.class)
                                        .map(Optional::of))
                        .orElseGet(() -> new Result.Success<>(Optional.empty()));
        return type.flatMap(found ->
                Result.attempt(
                        () -> {
                            HighFunctionDBUtil.updateDBVariable(
                                    symbol, rename.name(), found.orElse(null), SourceType.USER_DEFINED);
                            return rename.text();
                        },
                        UsrException.class));
    }
}
