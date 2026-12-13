package annotation;

import module java.base;

import ghidra.app.cmd.function.ApplyFunctionSignatureCmd;
import ghidra.app.cmd.function.FunctionRenameOption;
import ghidra.app.decompiler.DecompileResults;
import ghidra.app.util.NamespaceUtils;
import ghidra.app.util.cparser.C.CParserUtils;
import ghidra.app.util.cparser.C.ParseException;
import ghidra.app.util.cparser.C.TokenMgrError;
import ghidra.program.flatapi.FlatProgramAPI;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeConflictHandler;
import ghidra.program.model.data.DataTypeManager;
import ghidra.program.model.data.FunctionDefinitionDataType;
import ghidra.program.model.data.InvalidDataTypeException;
import ghidra.program.model.listing.CircularDependencyException;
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
import ghidra.util.exception.CancelledException;
import ghidra.util.exception.DuplicateNameException;
import ghidra.util.exception.InvalidInputException;
import ghidra.util.task.TaskMonitor;

import headless.Result;

// --- [OPERATIONS] ----------------------------------------------------------------------

public record Edits(Program program, TaskMonitor monitor) {

    // --- [NAMES]

    public Outcome name(Row row) {
        return Outcome.of(
                switch (row.kind()) {
                    case FUNCTION -> Outcome.Status.NAMED;
                    case LABEL -> Outcome.Status.LABELED;
                },
                row.address(),
                named(row));
    }

    private Result<String> named(Row row) {
        try {
            Namespace created =
                    NamespaceUtils.createNamespaceHierarchy(
                            row.namespace().orElse(null), null, program, SourceType.USER_DEFINED);
            Namespace namespace =
                    created.getSymbol().getSymbolType().equals(SymbolType.NAMESPACE)
                            ? NamespaceUtils.convertNamespaceToClass(created)
                            : created;
            return new Result.Success<>(
                    switch (row.kind()) {
                        case LABEL -> label(row, namespace);
                        case FUNCTION -> function(row, namespace);
                    });
        } catch (InvalidInputException
                | DuplicateNameException
                | CircularDependencyException exception) {
            return new Result.Failure<>(Result.cause(exception));
        }
    }

    private String label(Row row, Namespace namespace) throws InvalidInputException {
        Symbol label =
                program.getSymbolTable()
                        .createLabel(
                                row.address(),
                                row.name()
                                        .orElseThrow(() ->
                                                new InvalidInputException(
                                                        "Label row names no label")),
                                namespace,
                                SourceType.USER_DEFINED);
        label.setPrimary();
        row.comment()
                .ifPresent(text ->
                        program.getListing().setComment(row.address(), CommentType.PLATE, text));
        return label.getName(true);
    }

    private String function(Row row, Namespace namespace)
            throws InvalidInputException, DuplicateNameException, CircularDependencyException {
        Function function =
                Optional.ofNullable(program.getFunctionManager().getFunctionAt(row.address()))
                        .or(() ->
                                Optional.ofNullable(
                                        new FlatProgramAPI(program, monitor)
                                                .createFunction(row.address(), null)))
                        .orElseThrow(() ->
                                new InvalidInputException(
                                        "No function starts or disassembles here"));
        if (row.namespace().isPresent()) {
            function.setParentNamespace(namespace);
        }
        if (row.name().isPresent()) {
            function.setName(row.name().orElseThrow(), SourceType.USER_DEFINED);
        }
        row.comment().ifPresent(function::setComment);
        return function.getName(true);
    }

    // --- [PROTOTYPES]

    public Stream<Outcome> type(Row row, Function function) {
        return row.prototype().stream()
                .map(prototype ->
                        Outcome.of(
                                Outcome.Status.TYPED,
                                row.address(),
                                typed(row, function, prototype)));
    }

    private Result<String> typed(Row row, Function function, String prototype) {
        try {
            return switch (CParserUtils.parseSignature(
                    null, program, prototype.replace("*", "* "), false)) {
                case null ->
                        new Result.Failure<>("`%s` holds no function name".formatted(prototype));
                case FunctionDefinitionDataType definition -> {
                    var command =
                            new ApplyFunctionSignatureCmd(
                                    row.address(),
                                    definition,
                                    SourceType.USER_DEFINED,
                                    false,
                                    false,
                                    DataTypeConflictHandler.DEFAULT_HANDLER,
                                    FunctionRenameOption.NO_CHANGE);
                    yield command.applyTo(program, monitor)
                            ? new Result.Success<>(function.getPrototypeString(true, false))
                            : new Result.Failure<>(command.getStatusMsg());
                }
            };
        } catch (ParseException | TokenMgrError exception) {
            return new Result.Failure<>(
                    "`%s` did not parse (%s)"
                            .formatted(
                                    prototype,
                                    Result.cause(exception).lines().findFirst().orElse("")));
        }
    }

    // --- [LOCALS]

    public Stream<Outcome> remove(Row row, Function function) {
        return row.locals(Local.Removal.class)
                .<Result<String>>flatMap(removal -> {
                    List<Variable> matched =
                            List.of(
                                    function.getLocalVariables(variable ->
                                            removal.matcher().test(variable.getName())));
                    matched.forEach(function::removeVariable);
                    return matched.isEmpty()
                            ? Stream.of(
                                    new Result.Failure<>(
                                            "Local `%s` matches no stored local"
                                                    .formatted(removal.local())))
                            : matched.stream().map(Variable::getName).map(Result.Success::new);
                })
                .map(result -> Outcome.of(Outcome.Status.REMOVED, row.address(), result));
    }

    public Stream<Outcome> rename(Row row, Result<DecompileResults> decompiled) {
        DataTypeManager types = program.getDataTypeManager();
        var parser = new DataTypeParser(types, types, null, AllowedDataTypes.ALL);
        Result<Map<String, HighSymbol>> symbols =
                decompiled.map(results ->
                        results.getHighFunction().getLocalSymbolMap().getNameToSymbolMap());
        return row.locals(Local.Rename.class)
                .map(rename ->
                        Outcome.of(
                                Outcome.Status.RENAMED,
                                row.address(),
                                symbols.flatMap(found ->
                                        switch (found.get(rename.local())) {
                                            case null ->
                                                    new Result.Failure<>(
                                                            "Local `%s` matches no decompiled local"
                                                                    .formatted(rename.local()));
                                            case HighSymbol symbol ->
                                                    retype(parser, symbol, rename);
                                        })));
    }

    private static Result<String> retype(
            DataTypeParser parser, HighSymbol symbol, Local.Rename rename) {
        try {
            DataType type =
                    rename.type().isPresent() ? parser.parse(rename.type().orElseThrow()) : null;
            HighFunctionDBUtil.updateDBVariable(
                    symbol, rename.name(), type, SourceType.USER_DEFINED);
            return new Result.Success<>(rename.text());
        } catch (InvalidDataTypeException
                | CancelledException
                | InvalidInputException
                | DuplicateNameException exception) {
            return new Result.Failure<>(Result.cause(exception));
        }
    }
}
