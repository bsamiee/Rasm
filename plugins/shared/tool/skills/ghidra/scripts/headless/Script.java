package headless;

import ghidra.app.script.GhidraScript;
import ghidra.util.task.TaskMonitor;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class Script extends GhidraScript {
    public static final ScopedValue<TaskMonitor> MONITOR = ScopedValue.newInstance();

    @Override
    protected final void run() throws Exception {
        println(ScopedValue.where(MONITOR, monitor).call(this::body));
    }

    protected abstract String body() throws Exception;
}
