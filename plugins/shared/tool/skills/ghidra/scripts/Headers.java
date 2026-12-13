import module java.base;

import ghidra.framework.Application;

import headers.Argument;
import headers.Frontend;
import headers.IncludeTree;
import headers.Prototypes;

import headless.Report;
import headless.Result;
import headless.Script;
import headless.Usage;

import org.apache.commons.io.file.PathUtils;
import org.apache.commons.lang3.stream.Streams;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Headers extends Script {
    @Override
    protected String body() throws Exception {
        var usage = new Usage(getScriptName(), "report", Argument.FORM);
        Usage.Operands operands = usage.split(getScriptArgs());
        List<Argument> arguments = usage.values(Argument.parse(operands.rest()));
        List<Path> headers =
                usage.value(
                        Usage.nonEmpty(
                                Streams.instancesOf(Argument.Header.class, arguments)
                                        .map(Argument.Header::file)
                                        .toList(),
                                "header"));
        Path overlay = Files.createTempDirectory(Application.getUserTempDirectory().toPath(), "headers");
        try {
            var tree =
                    new IncludeTree(
                            Streams.instancesOf(Argument.Include.class, arguments)
                                    .map(Argument.Include::directory)
                                    .toList(),
                            overlay);
            IncludeTree.Overlay written = tree.write(headers);
            var frontend =
                    new Frontend(
                            currentProgram.getDataTypeManager(),
                            tree.searchPath(),
                            Streams.instancesOf(Argument.Define.class, arguments)
                                    .map(Argument.Define::option)
                                    .toList(),
                            Streams.instancesOf(Argument.Macros.class, arguments)
                                    .map(Argument.Macros::defines)
                                    .toList());
            List<Result<String>> parsed =
                    written.sources().entrySet().stream()
                            .map(entry -> frontend.parse(entry.getKey(), entry.getValue()))
                            .toList();
            frontend.equate();
            List<Result<String>> applied = Prototypes.apply(currentProgram, frontend.functions());
            var report =
                    new Report(
                            currentProgram,
                            List.of(
                                    Report.Section.rows(
                                            "PARSED", parsed.stream().flatMap(Result::values).toList()),
                                    Report.Section.faults(
                                            "FAILED",
                                            Stream.concat(
                                                    written.faults().stream(),
                                                    parsed.stream().flatMap(Result::faults))),
                                    Report.Section.comments(
                                            "PREPROCESSOR", frontend.preprocessorMessages()),
                                    Report.Section.comments("PARSER", frontend.parserMessages()),
                                    Report.Section.rows(
                                            "APPLIED", applied.stream().flatMap(Result::values).toList()),
                                    Report.Section.faults(
                                            "REJECTED", applied.stream().flatMap(Result::faults))),
                            operands.rest());
            return report.write(operands.out());
        } finally {
            PathUtils.deleteDirectory(overlay);
        }
    }
}
