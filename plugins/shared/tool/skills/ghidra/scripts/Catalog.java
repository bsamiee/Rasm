import module java.base;

import callgraph.Functions;

import com.google.common.collect.ImmutableSetMultimap;

import ghidra.program.model.data.StringDataInstance;
import ghidra.program.model.listing.Function;
import ghidra.program.util.DefinedDataIterator;

import headless.Report;
import headless.Script;
import headless.Usage;

import org.apache.commons.io.FilenameUtils;

import util.CollectionUtils;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Catalog extends Script {
    @Override
    protected String body() throws IOException {
        Path out = new Usage(getScriptName(), "out", "").only(getScriptArgs());
        List<Function> functions =
                Functions.internal(currentProgram).filter(Functions::isDecompilable).toList();
        ImmutableSetMultimap<Function, Function> calls = Functions.calls(functions);
        ImmutableSetMultimap<Function, Function> callers = calls.inverse();
        Stream<Row> strings =
                CollectionUtils.asStream(
                                DefinedDataIterator.byDataInstance(
                                        currentProgram, StringDataInstance::isString))
                        .map(data ->
                                Row.named(
                                        data.getAddress() + " " + data.getDefaultValueRepresentation(),
                                        "functions",
                                        Functions.referrers(data)));
        Stream<Row> imports =
                CollectionUtils.asStream(currentProgram.getFunctionManager().getExternalFunctions())
                        .map(function ->
                                Row.named(
                                        FilenameUtils.getName(
                                                        function.getExternalLocation().getLibraryName())
                                                + " "
                                                + function.getPrototypeString(false, false),
                                        "callers",
                                        callers.get(function).stream()));
        Stream<Row> sized =
                functions.stream()
                        .map(function ->
                                new Row(
                                        function.getBody().getNumAddresses(),
                                        "%s %s size=%s callers=%s callees=%s source=%s"
                                                .formatted(
                                                        function.getEntryPoint(),
                                                        function.getName(true),
                                                        function.getBody().getNumAddresses(),
                                                        callers.get(function).size(),
                                                        calls.get(function).size(),
                                                        function.getSymbol().getSource())));
        var report =
                new Report(
                        currentProgram,
                        List.of(
                                Row.section("STRINGS", strings),
                                Row.section("IMPORTS", imports),
                                Row.section("FUNCTIONS", sized)));
        return report.write(out);
    }

    // --- [ROWS]

    private record Row(long rank, String text) {
        static final Comparator<Row> ORDER =
                Comparator.comparingLong(Row::rank).reversed().thenComparing(Row::text);

        static Row named(String subject, String label, Stream<Function> functions) {
            List<String> names =
                    functions
                            .sorted(Functions.BY_ENTRY)
                            .map(function -> function.getName(true))
                            .toList();
            return new Row(
                    names.size(),
                    Stream.concat(Stream.of(subject, label + "=" + names.size()), names.stream())
                            .collect(Collectors.joining(" ")));
        }

        static Report.Section section(String name, Stream<Row> rows) {
            return Report.Section.rows(name, rows.sorted(ORDER).map(Row::text).toList());
        }
    }
}
