import module java.base;

import com.google.common.collect.Maps;

import ghidra.framework.Application;

import headers.Frontend;
import headers.IncludeTree;
import headers.Prototypes;

import headless.Fault;
import headless.Prefixed;
import headless.ReportScript;
import headless.Result;

import org.apache.commons.io.file.PathUtils;
import org.apache.commons.lang3.stream.Streams;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Headers extends ReportScript {

    // --- [ARGUMENTS]

    private static final Pattern MACRO = Pattern.compile("[A-Za-z_]\\w*(=.*)?");

    private sealed interface Argument {
        record Header(Path file) implements Argument {}

        record Include(Path directory) implements Argument {}

        record Define(String option) implements Argument {}

        record Macros(String defines) implements Argument {}
    }

    private enum Form implements Prefixed {
        MACROS("-imacros"),
        INCLUDE("-I"),
        DEFINE("-D"),
        OPTION("-"),
        HEADER("");

        private final String prefix;

        Form(String prefix) {
            this.prefix = prefix;
        }

        @Override
        public String prefix() {
            return prefix;
        }
    }

    private static Result<Argument> argument(String token) {
        Form form = Prefixed.match(Form.class, token).orElseThrow();
        String operand = form.operand(token);
        Path path = Path.of(operand).toAbsolutePath().normalize();
        Result<Argument> parsed =
                switch (form) {
                    case MACROS ->
                            Result.attempt(
                                    () -> new Argument.Macros(Files.readString(path)),
                                    IOException.class);
                    case INCLUDE ->
                            Result.cond(
                                    Files.isDirectory(path),
                                    new Argument.Include(path),
                                    new Fault.Refused("names no directory"));
                    case DEFINE ->
                            Result.cond(
                                    MACRO.matcher(operand).matches(),
                                    new Argument.Define(token),
                                    new Fault.Refused("names no macro"));
                    case OPTION -> new Result.Failure<>(new Fault.Refused("matches no usage form"));
                    case HEADER ->
                            Result.cond(
                                    Files.isRegularFile(path),
                                    new Argument.Header(path),
                                    new Fault.Refused("names no file"));
                };
        return parsed.mapFaults(fault -> new Fault.Within("Argument", token, fault));
    }

    // --- [SECTIONS]

    @Override
    protected String form() {
        return "<out> <header>... [-I<dir>]... [-D<name>[=<value>]]... [-imacros<file>]...";
    }

    @Override
    protected List<Section> sections(List<String> operands) throws Exception {
        List<Argument> arguments = value(Result.all(operands.stream().map(Headers::argument)));
        List<Path> headers =
                Streams.instancesOf(Argument.Header.class, arguments)
                        .map(Argument.Header::file)
                        .toList();
        List<Path> includes =
                Streams.instancesOf(Argument.Include.class, arguments)
                        .map(Argument.Include::directory)
                        .toList();
        List<String> defines =
                Streams.instancesOf(Argument.Define.class, arguments)
                        .map(Argument.Define::option)
                        .toList();
        List<String> macros =
                Streams.instancesOf(Argument.Macros.class, arguments)
                        .map(Argument.Macros::defines)
                        .toList();
        Path overlay =
                Files.createTempDirectory(Application.getUserTempDirectory().toPath(), "headers");
        try (AutoCloseable _ = () -> PathUtils.deleteDirectory(overlay)) {
            var tree = new IncludeTree(includes, overlay);
            Result.Parts<Path> written = tree.write(nonEmpty(headers, "header"));
            var frontend =
                    new Frontend(
                            currentProgram.getDataTypeManager(),
                            tree.searchPath(),
                            defines,
                            macros);
            Frontend.Parsed parsed = frontend.parse(Maps.toMap(written.values(), tree::target));
            Prototypes.apply(currentProgram, parsed.functions());
            Result.Parts<String> applied = Prototypes.compare(currentProgram, parsed.functions());
            return List.of(
                    new Section("PARSED", parsed.headers().values()),
                    Section.faults("FAILED", written, parsed.headers()),
                    Section.comments(
                            "PREPROCESSOR", parsed.preprocessor().lines().map(tree::original)),
                    Section.comments("PARSER", parsed.parser().lines().map(tree::original)),
                    new Section("APPLIED", applied.values()),
                    Section.faults("REJECTED", applied));
        }
    }
}
