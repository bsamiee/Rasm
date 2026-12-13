package headers;

import module java.base;

import callgraph.Functions;

import ghidra.app.cmd.function.ApplyFunctionDataTypesCmd;
import ghidra.app.util.opinion.MachoLoader;
import ghidra.program.model.data.CategoryPath;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.FunctionDefinition;
import ghidra.program.model.data.FunctionDefinitionDataType;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.SourceType;
import ghidra.program.model.symbol.Symbol;

import headless.Fault;
import headless.Result;
import headless.Script;

import util.CollectionUtils;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class Prototypes {
    private Prototypes() {}

    // --- [APPLICATION]

    public static List<Result<String>> apply(Program program, List<FunctionDefinition> definitions) {
        definitions.stream()
                .map(DataType::getCategoryPath)
                .distinct()
                .map(program.getDataTypeManager()::getCategory)
                .filter(Objects::nonNull)
                .forEach(category ->
                        new ApplyFunctionDataTypesCmd(
                                        category, null, SourceType.USER_DEFINED, true, false)
                                .applyTo(program, Script.MONITOR.get()));
        boolean underscored = MachoLoader.MACH_O_NAME.equals(program.getExecutableFormat());
        return definitions.stream()
                .flatMap(definition -> compare(program, definition, underscored))
                .toList();
    }

    private static Stream<Result<String>> compare(
            Program program, FunctionDefinition definition, boolean underscored) {
        String name = definition.getName();
        return Stream.concat(Stream.of(name), underscored ? Stream.of("_" + name) : Stream.empty())
                .map(program.getSymbolTable()::getSymbols)
                .flatMap(CollectionUtils::asStream)
                .map(Symbol::getObject)
                .flatMap(object ->
                        object instanceof Function function ? Stream.of(function) : Stream.empty())
                .map(Functions::target)
                .distinct()
                .sorted(Functions.BY_ENTRY)
                .map(function ->
                        Result.cond(
                                definition.isEquivalentSignature(
                                        new FunctionDefinitionDataType(
                                                CategoryPath.ROOT, name, function.getSignature(true))),
                                () -> "%s %s"
                                        .formatted(
                                                function.getEntryPoint(),
                                                function.getPrototypeString(true, false)),
                                () -> new Fault.AtAddress(
                                        function.getEntryPoint(),
                                        definition.getPrototypeString(),
                                        new Fault.Invalid(
                                                "Function",
                                                function.getPrototypeString(true, false),
                                                "keeps its prototype"))));
    }
}
