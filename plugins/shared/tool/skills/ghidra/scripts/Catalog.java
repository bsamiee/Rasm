import module java.base;

import ghidra.app.script.GhidraScript;
import ghidra.program.model.data.StringDataInstance;
import ghidra.program.model.listing.Function;
import ghidra.program.util.DefinedDataIterator;

import headless.Arguments;
import headless.Functions;
import headless.Report;

import util.CollectionUtils;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Catalog extends GhidraScript {

    // --- [ROWS]

    record Row(long rank, String text) {
        static final Comparator<Row> ORDER =
                Comparator.comparingLong(Row::rank).reversed().thenComparing(Row::text);

        static Row of(String subject, String label, Stream<Function> functions) {
            List<String> names =
                    functions
                            .sorted(Functions.BY_ENTRY)
                            .map(function -> " " + function.getName(true))
                            .toList();
            return new Row(
                    names.size(),
                    "%s %s=%s%s".formatted(subject, label, names.size(), String.join("", names)));
        }

        static Report.Section section(String name, Stream<Row> rows) {
            return Report.Section.rows(name, rows.sorted(ORDER).map(Row::text).toList());
        }
    }

    // --- [EXECUTION]

    @Override
    public void run() throws Exception {
        Path out = new Arguments.Usage(getScriptName(), "<out>").only(getScriptArgs());
        var sections =
                List.of(
                        Row.section(
                                "STRINGS",
                                CollectionUtils.asStream(
                                                DefinedDataIterator.byDataInstance(
                                                        currentProgram,
                                                        StringDataInstance::isString))
                                        .map(data ->
                                                Row.of(
                                                        data.getAddress()
                                                                + " "
                                                                + data
                                                                        .getDefaultValueRepresentation(),
                                                        "functions",
                                                        Functions.referrers(data)))),
                        Row.section(
                                "IMPORTS",
                                CollectionUtils.asStream(
                                                currentProgram
                                                        .getFunctionManager()
                                                        .getExternalFunctions())
                                        .map(function ->
                                                Row.of(
                                                        Path.of(
                                                                                function.getExternalLocation()
                                                                                        .getLibraryName())
                                                                        .getFileName()
                                                                + " "
                                                                + function.getPrototypeString(
                                                                        false, false),
                                                        "callers",
                                                        Functions.callers(function, monitor)))),
                        Row.section(
                                "FUNCTIONS",
                                Functions.internal(currentProgram)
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
                                                                    Functions.callers(
                                                                                    function,
                                                                                    monitor)
                                                                            .count(),
                                                                    Functions.callees(
                                                                                    function,
                                                                                    monitor)
                                                                            .count(),
                                                                    function.getSymbol()
                                                                            .getSource()));
                                        })));
        println(Report.write(out, currentProgram, sections, List.of()));
    }
}
