import module java.base;

import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeManager;

import headless.ReportScript;
import headless.Result.Outcome;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public class Drop extends ReportScript {
    enum Removal {
        REMOVED,
        KEPT,
        ABSENT
    }

    @Override
    protected String form() {
        return "<out> <path>...";
    }

    @Override
    protected List<Section> sections(List<String> operands) {
        DataTypeManager types = currentProgram.getDataTypeManager();
        List<Outcome<Removal>> removals =
                nonEmpty(operands, "data type path").stream()
                        .map(path -> new Outcome<>(drop(types, path), path))
                        .toList();
        return Section.byStatus(Removal.class, removals).toList();
    }

    private static Removal drop(DataTypeManager types, String path) {
        return switch (types.getDataType(path)) {
            case null -> Removal.ABSENT;
            case DataType type -> types.remove(type) ? Removal.REMOVED : Removal.KEPT;
        };
    }
}
