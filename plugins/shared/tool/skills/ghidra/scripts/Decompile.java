import module java.base;

import callgraph.Functions;
import callgraph.Neighbor;
import callgraph.Selection;

import com.google.common.collect.ImmutableMap;
import com.google.common.collect.ImmutableSetMultimap;

import decompiler.Block;
import decompiler.Decompilation;

import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeWriter;
import ghidra.program.model.listing.Function;

import headless.Fault;
import headless.Report;
import headless.Result;
import headless.Script;
import headless.Setting;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Decompile extends Script {
    @Override
    protected String body() throws Exception {
        Selection selection =
                Selection.parse(
                        getScriptName(),
                        EnumSet.allOf(Setting.class),
                        currentProgram,
                        getScriptArgs());
        List<Neighbor> neighbors =
                Neighbor.around(selection.seeds(), selection.callees(), selection.callers());
        Result<ImmutableMap<Function, Result<Block>>> decompiled =
                Decompilation.run(
                        currentProgram,
                        neighbors.stream()
                                .map(Neighbor::function)
                                .filter(Functions::isDecompilable)
                                .toList(),
                        selection.limits(),
                        Block::read);
        Map<Function, Result<Block>> blocks =
                decompiled.values().findFirst().orElseGet(ImmutableMap::of);
        ImmutableSetMultimap<Function, Function> callers =
                Functions.calls(
                                blocks.entrySet().stream()
                                        .filter(entry ->
                                                entry.getValue() instanceof Result.Success<Block>)
                                        .map(Map.Entry::getKey)
                                        .toList())
                        .inverse();
        List<Result<String>> texts =
                neighbors.stream().map(neighbor -> text(neighbor, blocks, callers)).toList();
        List<Block> read = blocks.values().stream().flatMap(Result::values).toList();
        SortedSet<DataType> types =
                read.stream()
                        .flatMap(block -> block.types().stream())
                        .collect(
                                Collectors.toCollection(() ->
                                        new TreeSet<>(Comparator.comparing(DataType::getPathName))));
        var declarations = new StringWriter();
        new DataTypeWriter(currentProgram.getDataTypeManager(), declarations)
                .write(List.copyOf(types), Script.MONITOR.get());
        List<String> globals =
                read.stream()
                        .flatMap(block -> block.globals().stream())
                        .collect(Collectors.toCollection(() -> new TreeSet<>(Block.Global.BY_ADDRESS)))
                        .stream()
                        .map(Block.Global::row)
                        .toList();
        var report =
                new Report(
                        currentProgram,
                        List.of(
                                Report.Section.rows(
                                        "FUNCTIONS", texts.stream().flatMap(Result::values).toList()),
                                Report.Section.faults(
                                        "FAILED",
                                        Stream.concat(
                                                decompiled.faults(),
                                                texts.stream().flatMap(Result::faults))),
                                Report.Section.rows("GLOBALS", globals),
                                new Report.Section(
                                        "TYPES", types.size(), declarations.toString().lines().toList())),
                        selection.arguments());
        return report.write(selection.out());
    }

    // --- [BLOCKS]

    private static Result<String> text(
            Neighbor neighbor,
            Map<Function, Result<Block>> blocks,
            ImmutableSetMultimap<Function, Function> callers) {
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
                List<String> named =
                        callers.get(function).stream()
                                .sorted(Functions.BY_ENTRY)
                                .map(caller -> caller.getName(true))
                                .toList();
                yield new Result.Success<>(
                        "%s\n// %s size=%s %s callers=%s%s\n%s"
                                .formatted(
                                        header,
                                        function.getEntryPoint(),
                                        function.getBody().getNumAddresses(),
                                        neighbor.role().text(),
                                        named.size(),
                                        named.isEmpty() ? "" : ": " + String.join(", ", named),
                                        block.body()));
            }
            case Result.Failure(var faults) ->
                    new Result.Failure<String>(faults)
                            .mapFaults(fault ->
                                    new Fault.AtAddress(
                                            function.getEntryPoint(),
                                            function.getName(true) + " " + neighbor.role().text(),
                                            fault));
        };
    }
}
