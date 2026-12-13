import module java.base;

import callgraph.Functions;

import headless.Report;
import headless.Script;
import headless.Usage;

import objc.MessageStubs;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Stubs extends Script {
    @Override
    protected String body() throws IOException {
        Path out = new Usage(getScriptName(), "out", "").only(getScriptArgs());
        var report =
                new Report(
                        currentProgram,
                        Report.Section.byStatus(
                                MessageStubs.Status.class,
                                Functions.internal(currentProgram)
                                        .filter(MessageStubs::isStub)
                                        .map(MessageStubs::rename)
                                        .toList()));
        return report.write(out);
    }
}
