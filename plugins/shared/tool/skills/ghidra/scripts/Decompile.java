import module java.base;

import callgraph.Functions;
import callgraph.Neighbor;
import callgraph.Selection;
import callgraph.Selection.Setting;

import com.google.common.collect.ImmutableMap;
import com.google.common.collect.ImmutableSetMultimap;
import com.google.common.collect.Maps;

import decompiler.Block;
import decompiler.Decompilation;

import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeWriter;
import ghidra.program.model.listing.Function;

import headless.ReportScript;
import headless.Result;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Decompile extends ReportScript {
    private static final Set<Setting> SETTINGS = EnumSet.allOf(Setting.class);

    @Override
    protected String form() {
        return "<out> " + Selection.form(SETTINGS);
    }

    @Override
    protected List<Section> sections(List<String> operands) throws Exception {
        Selection selection = value(Selection.parse(SETTINGS, currentProgram, operands));
        List<Neighbor> neighbors =
                Neighbor.around(selection.seeds(), selection.callees(), selection.callers());
        Map<Function, String> subjects =
                neighbors.stream()
                        .filter(neighbor -> Functions.isDecompilable(neighbor.function()))
                        .collect(
                                ImmutableMap.toImmutableMap(
                                        Neighbor::function,
                                        neighbor ->
                                                neighbor.function().getName(true)
                                                        + " "
                                                        + neighbor.role().text()));
        Result.Parts<Block> decompiled =
                Decompilation.run(currentProgram, subjects, selection.limits(), Block::read);
        ImmutableMap<Function, Block> blocks =
                Maps.uniqueIndex(decompiled.values(), Block::function);
        ImmutableSetMultimap<Function, Function> callers =
                Functions.calls(blocks.keySet()).inverse();
        List<String> texts =
                neighbors.stream().flatMap(neighbor -> text(neighbor, blocks, callers)).toList();
        Set<DataType> types =
                decompiled.values().stream()
                        .flatMap(block -> block.types().stream())
                        .collect(distinct(DataType::getPathName));
        var declarations = new StringWriter();
        new DataTypeWriter(currentProgram.getDataTypeManager(), declarations)
                .write(List.copyOf(types), MONITOR.get());
        Set<Block.Global> globals =
                decompiled.values().stream()
                        .flatMap(block -> block.globals().stream())
                        .collect(distinct(Block.Global::address));
        return List.of(
                new Section("FUNCTIONS", texts),
                Section.faults("FAILED", decompiled.faults()),
                new Section("GLOBALS", globals.stream().map(Block.Global::row).toList()),
                new Section("TYPES", types.size(), declarations.toString().lines().toList()));
    }

    private static <T, K extends Comparable<? super K>> Collector<T, ?, TreeSet<T>> distinct(
            java.util.function.Function<T, K> key) {
        return Collectors.toCollection(() -> new TreeSet<>(Comparator.comparing(key)));
    }

    // --- [BLOCKS]

    private static Stream<String> text(
            Neighbor neighbor,
            Map<Function, Block> blocks,
            ImmutableSetMultimap<Function, Function> callers) {
        Function function = neighbor.function();
        String header =
                "%s\n// %s"
                        .formatted(
                                Section.subdivider(function.getName(true)),
                                function.getEntryPoint());
        if (Functions.isForwarder(function)) {
            String kind = function.isThunk() ? "thunk" : "stub";
            return Stream.of(
                    "%s %s -> %s"
                            .formatted(header, kind, Functions.target(function).getName(true)));
        }
        List<String> names = Functions.names(callers.get(function).stream());
        return Stream.ofNullable(blocks.get(function))
                .map(block ->
                        "%s size=%s %s callers=%s%s\n%s"
                                .formatted(
                                        header,
                                        function.getBody().getNumAddresses(),
                                        neighbor.role().text(),
                                        names.size(),
                                        names.isEmpty() ? "" : ": " + String.join(", ", names),
                                        block.body()));
    }
}
