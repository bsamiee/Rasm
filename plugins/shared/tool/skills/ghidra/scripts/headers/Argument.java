package headers;

import module java.base;

import headless.Fault;
import headless.Result;

import org.apache.commons.lang3.mutable.MutableBoolean;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Argument {
    String FORM = "<header>... [-I<dir>]... [-D<name>[=<value>]]... [-imacros <file>]...";

    String MACROS = "-imacros";

    record Header(Path file) implements Argument {}

    record Include(Path directory) implements Argument {}

    record Define(String option) implements Argument {}

    record Macros(String defines) implements Argument {}

    enum Form {
        INCLUDE("-I"),
        DEFINE("-D"),
        OPTION("-"),
        HEADER("");

        private static final Pattern NAME = Pattern.compile("[A-Za-z_]\\w*(=.*)?");

        private final String prefix;

        Form(String prefix) {
            this.prefix = prefix;
        }

        static Result<Argument> read(String token) {
            Form form =
                    Arrays.stream(values())
                            .filter(each -> token.startsWith(each.prefix))
                            .findFirst()
                            .orElseThrow();
            String operand = token.substring(form.prefix.length());
            return switch (form) {
                case INCLUDE ->
                        existing(operand, Files::isDirectory, "Include", token, "names no directory")
                                .map(Include::new);
                case DEFINE ->
                        Result.cond(
                                NAME.matcher(operand).matches(),
                                () -> new Define(token),
                                () -> new Fault.Invalid("Define", token, "names no macro"));
                case OPTION ->
                        new Result.Failure<>(
                                new Fault.Invalid("Argument", token, "matches no usage form"));
                case HEADER ->
                        existing(operand, Files::isRegularFile, "Header", token, "names no file")
                                .map(Header::new);
            };
        }

        private static Result<Path> existing(
                String operand, Predicate<Path> test, String noun, String token, String reason) {
            Path path = Path.of(operand).toAbsolutePath().normalize();
            return Result.cond(
                    test.test(path), () -> path, () -> new Fault.Invalid(noun, token, reason));
        }
    }

    // --- [PARSING]

    static Stream<Result<Argument>> parse(List<String> tokens) {
        return tokens.stream()
                .gather(
                        Gatherer.<String, MutableBoolean, Result<Argument>>ofSequential(
                                MutableBoolean::new,
                                Gatherer.Integrator.ofGreedy((pending, token, sink) -> {
                                    if (pending.isTrue()) {
                                        pending.setFalse();
                                        return sink.push(macros(token));
                                    }
                                    if (MACROS.equals(token)) {
                                        pending.setTrue();
                                        return true;
                                    }
                                    return sink.push(Form.read(token));
                                }),
                                (pending, sink) -> {
                                    if (pending.isTrue()) {
                                        sink.push(
                                                new Result.Failure<>(
                                                        new Fault.Invalid(
                                                                "Argument", MACROS, "names no file")));
                                    }
                                }));
    }

    private static Result<Argument> macros(String file) {
        return Result.<Argument>attempt(
                        () -> new Macros(Files.readString(Path.of(file))), IOException.class)
                .mapFaults(fault -> new Fault.Within("Macros file", file, fault));
    }
}
