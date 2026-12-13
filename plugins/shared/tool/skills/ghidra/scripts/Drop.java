import module java.base;

import ghidra.app.script.GhidraScript;
import ghidra.program.model.data.DataTypeManager;

import headless.Report;
import headless.Usage;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Drop extends GhidraScript {
    @Override
    public void run() throws Exception {
        var usage = new Usage(getScriptName(), "<report> <path>...");
        String[] args = getScriptArgs();
        Path out = usage.out(args);
        List<String> paths = usage.operands(args);
        usage.reject(Stream.of("Arguments name no data type path").filter(_ -> paths.isEmpty()));
        DataTypeManager types = currentProgram.getDataTypeManager();
        Map<Boolean, List<String>> removed =
                paths.stream()
                        .collect(
                                Collectors.partitioningBy(path ->
                                        Optional.ofNullable(types.getDataType(path))
                                                .map(types::remove)
                                                .orElse(false)));
        var report =
                new Report(
                        currentProgram,
                        List.of(
                                Report.Section.rows("REMOVED", removed.get(true)),
                                Report.Section.rows("ABSENT", removed.get(false))),
                        paths);
        println(report.write(out));
    }
}
