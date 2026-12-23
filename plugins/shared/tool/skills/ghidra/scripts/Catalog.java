import module java.base;

import callgraph.Functions;

import com.google.common.collect.ImmutableSetMultimap;

import ghidra.program.model.listing.Function;

import headless.ReportScript;

import org.apache.commons.io.FilenameUtils;

import util.CollectionUtils;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public class Catalog extends ReportScript {

    // --- [REPORT]

    @Override
    protected List<Section> sections(List<String> operands) {
        none(operands);
        List<Function> functions =
                Functions.internal(currentProgram).filter(Functions::isDecompilable).toList();
        ImmutableSetMultimap<Function, Function> calls = Functions.calls(functions);
        ImmutableSetMultimap<Function, Function> callers = calls.inverse();
        Stream<Row> strings =
                Functions.strings(currentProgram)
                        .map(data ->
                                Row.named(
                                        data.getAddress()
                                                + " "
                                                + data.getDefaultValueRepresentation(),
                                        "functions",
                                        Functions.referrers(data)));
        Stream<Row> imports =
                CollectionUtils.asStream(currentProgram.getFunctionManager().getExternalFunctions())
                        .map(function ->
                                Row.named(
                                        prototype(function),
                                        "callers",
                                        callers.get(function).stream()));
        Stream<Row> sized =
                functions.stream()
                        .map(function ->
                                Row.sized(
                                        function,
                                        callers.get(function).size(),
                                        calls.get(function).size()));
        return List.of(
                Row.section("STRINGS", strings),
                Row.section("IMPORTS", imports),
                Row.section("FUNCTIONS", sized));
    }

    // --- [ROWS]

    private record Row(long rank, String text) {
        static final Comparator<Row> ORDER =
                Comparator.comparingLong(Row::rank).reversed().thenComparing(Row::text);

        static Row named(String subject, String label, Stream<Function> functions) {
            List<String> names = Functions.names(functions);
            String counted = "%s %s=%s".formatted(subject, label, names.size());
            return new Row(
                    names.size(),
                    Stream.concat(Stream.of(counted), names.stream())
                            .collect(Collectors.joining(" ")));
        }

        static Row sized(Function function, int callers, int callees) {
            long size = function.getBody().getNumAddresses();
            return new Row(
                    size,
                    "%s %s size=%s callers=%s callees=%s source=%s"
                            .formatted(
                                    function.getEntryPoint(),
                                    function.getName(true),
                                    size,
                                    callers,
                                    callees,
                                    function.getSymbol().getSource()));
        }

        static Section section(String name, Stream<Row> rows) {
            return new Section(name, rows.sorted(ORDER).map(Row::text).toList());
        }
    }

    private static String prototype(Function external) {
        return FilenameUtils.getName(external.getExternalLocation().getLibraryName())
                + " "
                + external.getPrototypeString(false, false);
    }
}
