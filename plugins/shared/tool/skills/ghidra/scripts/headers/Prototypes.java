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

    public static Result.Parts<String> apply(
            Program program, List<FunctionDefinition> definitions) {
        definitions.stream()
                .map(DataType::getCategoryPath)
                .distinct()
                .map(program.getDataTypeManager()::getCategory)
                .filter(Objects::nonNull)
                .map(category ->
                        new ApplyFunctionDataTypesCmd(
                                category, null, SourceType.USER_DEFINED, true, false))
                .forEach(command -> command.applyTo(program, Script.MONITOR.get()));
        return Result.partition(
                definitions.stream()
                        .flatMap(definition ->
                                functions(program, definition.getName())
                                        .map(function -> compare(definition, function))));
    }

    private static Stream<Function> functions(Program program, String name) {
        List<String> names =
                MachoLoader.MACH_O_NAME.equals(program.getExecutableFormat())
                        ? List.of(name, "_" + name)
                        : List.of(name);
        return names.stream()
                .map(program.getSymbolTable()::getSymbols)
                .flatMap(CollectionUtils::asStream)
                .map(Symbol::getObject)
                .filter(Function.class::isInstance)
                .map(Function.class::cast)
                .map(Functions::target)
                .distinct()
                .sorted(Functions.BY_ENTRY);
    }

    private static Result<String> compare(FunctionDefinition wanted, Function function) {
        String present = function.getPrototypeString(true, false);
        var signature =
                new FunctionDefinitionDataType(
                        CategoryPath.ROOT, wanted.getName(), function.getSignature(true));
        return Result.cond(
                wanted.isEquivalentSignature(signature),
                () -> function.getEntryPoint() + " " + present,
                new Fault.AtAddress(
                        function.getEntryPoint(),
                        function.getName(true),
                        new Fault.Mismatch(wanted.getPrototypeString(), present)));
    }
}
