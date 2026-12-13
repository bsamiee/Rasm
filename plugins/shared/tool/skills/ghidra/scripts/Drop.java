import module java.base;

import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeManager;

import headless.Outcome;
import headless.Report;
import headless.Script;
import headless.Usage;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Drop extends Script {
    enum Removal {
        REMOVED,
        KEPT,
        ABSENT
    }

    @Override
    protected String body() throws IOException {
        var usage = new Usage(getScriptName(), "report", "<path>...");
        Usage.Operands operands = usage.split(getScriptArgs());
        List<String> paths = usage.value(Usage.nonEmpty(operands.rest(), "data type path"));
        DataTypeManager types = currentProgram.getDataTypeManager();
        List<Outcome<Removal>> removals = paths.stream().map(path -> drop(types, path)).toList();
        return new Report(currentProgram, Report.Section.byStatus(Removal.class, removals), paths)
                .write(operands.out());
    }

    // --- [REMOVALS]

    private static Outcome<Removal> drop(DataTypeManager types, String path) {
        return new Outcome<>(
                switch (types.getDataType(path)) {
                    case null -> Removal.ABSENT;
                    case DataType type -> types.remove(type) ? Removal.REMOVED : Removal.KEPT;
                },
                path);
    }
}
