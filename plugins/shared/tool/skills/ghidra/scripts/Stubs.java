import module java.base;

import callgraph.Functions;

import headless.ReportScript;
import headless.Result;
import headless.Result.Outcome;

import objc.MessageStubs;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public class Stubs extends ReportScript {
    @Override
    protected List<Section> sections(List<String> operands) {
        none(operands);
        Result.Parts<Outcome<MessageStubs.Status>> renamed =
                Result.partition(
                        Functions.internal(currentProgram)
                                .filter(MessageStubs::isStub)
                                .map(MessageStubs::rename));
        return Stream.concat(
                        Section.byStatus(MessageStubs.Status.class, renamed.values()),
                        Stream.of(Section.faults("REJECTED", renamed)))
                .toList();
    }
}
