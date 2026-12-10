import module java.base;

import com.google.common.collect.ImmutableListMultimap;
import com.google.common.collect.Multimaps;

import ghidra.app.script.GhidraScript;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeManager;

import headless.Arguments;
import headless.Report;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Drop extends GhidraScript {
    @Override
    public void run() throws Exception {
        var usage = new Arguments.Usage(getScriptName(), "<report> <path>...");
        String[] args = getScriptArgs();
        Path out = usage.out(args);
        List<String> paths = usage.operands(args);
        usage.values(usage.<String>require(!paths.isEmpty(), "data type path"));
        DataTypeManager types = currentProgram.getDataTypeManager();
        ImmutableListMultimap<Boolean, String> removed =
                Multimaps.index(
                        paths,
                        path -> {
                            DataType type = types.getDataType(path);
                            return type != null && types.remove(type);
                        });
        var sections =
                List.of(
                        Report.Section.rows("REMOVED", removed.get(true)),
                        Report.Section.rows("ABSENT", removed.get(false)));
        println(Report.write(out, currentProgram, sections, paths));
    }
}
