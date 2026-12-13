import module java.base;

import callgraph.Functions;

import ghidra.app.script.GhidraScript;

import headless.Report;
import headless.Usage;

import objc.MessageStubs;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Stubs extends GhidraScript {
    @Override
    public void run() throws Exception {
        Path out = new Usage(getScriptName(), "<out>").only(getScriptArgs());
        Map<MessageStubs.Status, List<String>> renamings =
                Functions.internal(currentProgram)
                        .filter(MessageStubs::isStub)
                        .map(MessageStubs::rename)
                        .collect(
                                Collectors.groupingBy(
                                        MessageStubs.Renaming::status,
                                        () -> new EnumMap<>(MessageStubs.Status.class),
                                        Collectors.mapping(
                                                MessageStubs.Renaming::row,
                                                Collectors.toUnmodifiableList())));
        var report =
                new Report(
                        currentProgram,
                        Arrays.stream(MessageStubs.Status.values())
                                .map(status ->
                                        Report.Section.rows(
                                                status.name(),
                                                renamings.getOrDefault(status, List.of())))
                                .toList(),
                        List.of());
        println(report.write(out));
    }
}
