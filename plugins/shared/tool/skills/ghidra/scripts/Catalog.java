import module java.base;

import callgraph.Functions;

import ghidra.app.script.GhidraScript;
import ghidra.program.model.data.StringDataInstance;
import ghidra.program.model.listing.Function;
import ghidra.program.util.DefinedDataIterator;

import headless.Report;
import headless.Usage;

import util.CollectionUtils;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Catalog extends GhidraScript {

    // --- [ROWS]

    record Row(long rank, String text) {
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

    // --- [SECTIONS]

    private Stream<Row> strings() {
        return CollectionUtils.asStream(
                        DefinedDataIterator.byDataInstance(
                                currentProgram, StringDataInstance::isString))
                .map(data ->
                        Row.named(
                                data.getAddress() + " " + data.getDefaultValueRepresentation(),
                                "functions",
                                Functions.referrers(data)));
    }

    private Stream<Row> imports() {
        return CollectionUtils.asStream(currentProgram.getFunctionManager().getExternalFunctions())
                .map(function ->
                        Row.named(
                                Path.of(function.getExternalLocation().getLibraryName())
                                                .getFileName()
                                        + " "
                                        + function.getPrototypeString(false, false),
                                "callers",
                                Functions.callers(function, monitor)));
    }

    private Stream<Row> functions() {
        return Functions.internal(currentProgram)
                .filter(Functions::isDecompilable)
                .map(function -> {
                    long size = function.getBody().getNumAddresses();
                    return new Row(
                            size,
                            "%s %s size=%s callers=%s callees=%s source=%s"
                                    .formatted(
                                            function.getEntryPoint(),
                                            function.getName(true),
                                            size,
                                            Functions.callers(function, monitor).count(),
                                            Functions.callees(function, monitor).count(),
                                            function.getSymbol().getSource()));
                });
    }

    @Override
    public void run() throws Exception {
        Path out = new Usage(getScriptName(), "<out>").only(getScriptArgs());
        var report =
                new Report(
                        currentProgram,
                        List.of(
                                Row.section("STRINGS", strings()),
                                Row.section("IMPORTS", imports()),
                                Row.section("FUNCTIONS", functions())),
                        List.of());
        println(report.write(out));
    }
}
