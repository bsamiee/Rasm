package headers;

import module java.base;

import callgraph.Functions;

import ghidra.app.cmd.function.ApplyFunctionDataTypesCmd;
import ghidra.program.model.data.CategoryPath;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.FunctionDefinition;
import ghidra.program.model.data.FunctionDefinitionDataType;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.SourceType;
import ghidra.program.model.symbol.Symbol;
import ghidra.util.task.TaskMonitor;

import headless.Result;

import util.CollectionUtils;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class Prototypes {
    private Prototypes() {}

    // --- [APPLICATION]

    public static List<Result<String>> apply(
            Program program, List<FunctionDefinition> definitions, TaskMonitor monitor) {
        definitions.stream()
                .map(DataType::getCategoryPath)
                .distinct()
                .map(program.getDataTypeManager()::getCategory)
                .filter(Objects::nonNull)
                .forEach(category ->
                        new ApplyFunctionDataTypesCmd(
                                        category, null, SourceType.USER_DEFINED, true, false)
                                .applyTo(program, monitor));
        return definitions.stream().flatMap(definition -> compare(program, definition)).toList();
    }

    private static Stream<Result<String>> compare(Program program, FunctionDefinition definition) {
        return Stream.of(definition.getName(), "_" + definition.getName())
                .map(program.getSymbolTable()::getSymbols)
                .flatMap(CollectionUtils::asStream)
                .map(Symbol::getObject)
                .flatMap(object ->
                        object instanceof Function function ? Stream.of(function) : Stream.empty())
                .map(Functions::target)
                .distinct()
                .sorted(Functions.BY_ENTRY)
                .map(function ->
                        definition.isEquivalentSignature(
                                        new FunctionDefinitionDataType(
                                                CategoryPath.ROOT,
                                                definition.getName(),
                                                function.getSignature(true)))
                                ? new Result.Success<>(
                                        "%s %s"
                                                .formatted(
                                                        function.getEntryPoint(),
                                                        function.getPrototypeString(true, false)))
                                : new Result.Failure<>(
                                        "%s %s keeps %s"
                                                .formatted(
                                                        function.getEntryPoint(),
                                                        definition.getPrototypeString(),
                                                        function.getPrototypeString(true, false))));
    }
}
