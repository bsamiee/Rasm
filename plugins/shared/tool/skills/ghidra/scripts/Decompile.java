import module java.base;

import callgraph.Functions;
import callgraph.Neighbor;
import callgraph.Selection;

import decompiler.Block;
import decompiler.Decompilation;

import ghidra.app.script.GhidraScript;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeWriter;
import ghidra.program.model.listing.Function;

import headless.Report;
import headless.Result;
import headless.Setting;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Decompile extends GhidraScript {
    @Override
    public void run() throws Exception {
        Selection selection =
                Selection.parse(
                        getScriptName(),
                        EnumSet.allOf(Setting.class),
                        currentProgram,
                        getScriptArgs());
        List<Neighbor> neighbors =
                Neighbor.around(
                        selection.seeds(),
                        selection.read(Setting.CALLEES),
                        selection.read(Setting.CALLERS),
                        monitor);
        SequencedMap<Function, Result<Block>> blocks =
                Decompilation.run(
                        currentProgram,
                        neighbors.stream()
                                .map(Neighbor::function)
                                .filter(Functions::isDecompilable)
                                .toList(),
                        selection.settings(),
                        Block::read,
                        monitor);
        List<Result<String>> texts =
                neighbors.stream().map(neighbor -> text(neighbor, blocks)).toList();
        SortedSet<DataType> types =
                blocks.values().stream()
                        .flatMap(Result::values)
                        .flatMap(block -> block.types().stream())
                        .collect(
                                Collectors.toCollection(() ->
                                        new TreeSet<>(
                                                Comparator.comparing(DataType::getPathName))));
        var declarations = new StringWriter();
        new DataTypeWriter(currentProgram.getDataTypeManager(), declarations)
                .write(List.copyOf(types), monitor);
        var report =
                new Report(
                        currentProgram,
                        Stream.concat(
                                        Report.Section.outcomes("FUNCTIONS", "FAILED", texts)
                                                .stream(),
                                        Stream.of(
                                                Report.Section.rows(
                                                        "GLOBALS",
                                                        blocks.values().stream()
                                                                .flatMap(Result::values)
                                                                .flatMap(block ->
                                                                        block.globals().stream())
                                                                .collect(
                                                                        Collectors.toCollection(
                                                                                () ->
                                                                                        new TreeSet<>(
                                                                                                Block
                                                                                                        .BY_ADDRESS)))
                                                                .stream()
                                                                .map(Block.Global::row)
                                                                .toList()),
                                                new Report.Section(
                                                        "TYPES",
                                                        types.size(),
                                                        declarations.toString().lines().toList())))
                                .toList(),
                        selection.arguments());
        println(report.write(selection.out()));
    }

    private Result<String> text(Neighbor neighbor, Map<Function, Result<Block>> blocks) {
        Function function = neighbor.function();
        String header = Report.subdivider(function.getName(true));
        return switch (blocks.get(function)) {
            case null ->
                    new Result.Success<>(
                            "%s\n// %s %s -> %s"
                                    .formatted(
                                            header,
                                            function.getEntryPoint(),
                                            function.isThunk() ? "thunk" : "stub",
                                            Functions.target(function).getName(true)));
            case Result.Success(var block) -> {
                List<String> callers =
                        Functions.callers(function, monitor)
                                .filter(caller -> blocks.get(caller) instanceof Result.Success<?>)
                                .sorted(Functions.BY_ENTRY)
                                .map(caller -> caller.getName(true))
                                .toList();
                yield new Result.Success<>(
                        "%s\n// %s size=%s %s callers=%s%s\n%s"
                                .formatted(
                                        header,
                                        function.getEntryPoint(),
                                        function.getBody().getNumAddresses(),
                                        neighbor.role(),
                                        callers.size(),
                                        callers.isEmpty() ? "" : ": " + String.join(", ", callers),
                                        block.body()));
            }
            case Result.Failure(var cause) ->
                    new Result.Failure<>(
                            "%s %s %s: %s"
                                    .formatted(
                                            function.getEntryPoint(),
                                            function.getName(true),
                                            neighbor.role(),
                                            cause));
        };
    }
}
