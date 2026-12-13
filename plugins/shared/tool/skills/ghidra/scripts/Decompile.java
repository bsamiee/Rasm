import module java.base;

import callgraph.Functions;
import callgraph.Neighbor;
import callgraph.Selection;
import callgraph.Selection.Setting;

import com.google.common.collect.ImmutableMap;
import com.google.common.collect.ImmutableSetMultimap;
import com.google.common.collect.ImmutableSortedSet;
import com.google.common.collect.Maps;

import decompilation.Block;
import decompilation.Decompilation;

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
        ImmutableMap<Function, String> subjects =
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
        ImmutableSortedSet<DataType> types =
                decompiled.values().stream()
                        .flatMap(block -> block.types().stream())
                        .collect(
                                ImmutableSortedSet.toImmutableSortedSet(
                                        Comparator.comparing(DataType::getPathName)));
        var declarations = new StringWriter();
        new DataTypeWriter(currentProgram.getDataTypeManager(), declarations)
                .write(types.asList(), MONITOR.get());
        ImmutableSortedSet<Block.Global> globals =
                decompiled.values().stream()
                        .flatMap(block -> block.globals().stream())
                        .collect(
                                ImmutableSortedSet.toImmutableSortedSet(
                                        Comparator.comparing(Block.Global::address)));
        return List.of(
                new Section("FUNCTIONS", texts),
                Section.faults("FAILED", decompiled),
                new Section("GLOBALS", globals.stream().map(Block.Global::row).toList()),
                new Section("TYPES", types.size(), declarations.toString().lines().toList()));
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
        List<String> names = Functions.names(callers.get(function).stream());
        return Functions.isForwarder(function)
                ? Stream.of(
                        "%s %s -> %s"
                                .formatted(
                                        header,
                                        function.isThunk() ? "thunk" : "stub",
                                        Functions.target(function).getName(true)))
                : Stream.ofNullable(blocks.get(function))
                        .map(block ->
                                "%s size=%s %s callers=%s%s\n%s"
                                        .formatted(
                                                header,
                                                function.getBody().getNumAddresses(),
                                                neighbor.role().text(),
                                                names.size(),
                                                names.isEmpty()
                                                        ? ""
                                                        : ": " + String.join(", ", names),
                                                block.body()));
    }
}
