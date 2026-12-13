import module java.base;

import ghidra.app.script.GhidraScript;
import ghidra.framework.Application;

import headers.Argument;
import headers.Frontend;
import headers.IncludeTree;
import headers.Prototypes;

import headless.Report;
import headless.Result;
import headless.Usage;

import org.apache.commons.io.FileUtils;
import org.apache.commons.lang3.stream.Streams;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Headers extends GhidraScript {
    @Override
    public void run() throws Exception {
        var usage = new Usage(getScriptName(), Argument.FORM);
        String[] args = getScriptArgs();
        Path out = usage.out(args);
        List<String> tokens = usage.operands(args);
        List<Result<Argument>> parsed = Argument.parse(tokens).toList();
        List<Argument> arguments =
                usage.values(
                        Stream.concat(
                                parsed.stream(),
                                usage.<Argument>require(
                                        parsed.stream()
                                                .flatMap(Result::values)
                                                .anyMatch(Argument.Header.class::isInstance),
                                        "header")));
        Path overlay =
                Files.createTempDirectory(Application.getUserTempDirectory().toPath(), "headers");
        try {
            var tree =
                    new IncludeTree(
                            Streams.instancesOf(Argument.Include.class, arguments)
                                    .map(Argument.Include::directory)
                                    .toList(),
                            overlay);
            Map<Path, Path> sources =
                    tree.write(
                            Streams.instancesOf(Argument.Header.class, arguments)
                                    .map(Argument.Header::file)
                                    .toList());
            var frontend =
                    Frontend.open(
                            currentProgram.getDataTypeManager(),
                            tree.searchPath(),
                            Streams.instancesOf(Argument.Define.class, arguments)
                                    .map(Argument.Define::option)
                                    .toList(),
                            Streams.instancesOf(Argument.Macros.class, arguments)
                                    .map(Argument.Macros::defines)
                                    .toList(),
                            monitor);
            List<Result<String>> headers =
                    sources.entrySet().stream()
                            .map(entry -> frontend.parse(entry.getKey(), entry.getValue()))
                            .toList();
            frontend.equate(currentProgram.getDataTypeManager());
            List<Result<String>> applied =
                    Prototypes.apply(currentProgram, frontend.functions(), monitor);
            var report =
                    new Report(
                            currentProgram,
                            Stream.of(
                                            Report.Section.outcomes("PARSED", "FAILED", headers)
                                                    .stream(),
                                            Stream.of(
                                                    Report.Section.comments(
                                                            "PREPROCESSOR",
                                                            frontend.preprocessorMessages()),
                                                    Report.Section.comments(
                                                            "PARSER", frontend.parserMessages())),
                                            Stream.of(
                                                    Report.Section.rows(
                                                            "APPLIED",
                                                            applied.stream()
                                                                    .flatMap(Result::values)
                                                                    .toList()),
                                                    Report.Section.rows(
                                                            "REJECTED",
                                                            applied.stream()
                                                                    .flatMap(Result::failures)
                                                                    .toList())))
                                    .flatMap(stream -> stream)
                                    .toList(),
                            tokens);
            println(report.write(out));
        } finally {
            FileUtils.deleteQuietly(overlay.toFile());
        }
    }
}
