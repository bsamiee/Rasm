package headless;

import module java.base;

import ghidra.program.model.listing.Program;

import org.apache.commons.lang3.StringUtils;

// --- [MODELS] --------------------------------------------------------------------------

public record Report(Program program, List<Report.Section> sections, List<String> arguments) {

    // --- [SECTIONS]

    public record Section(String name, long count, List<String> lines) {
        public static Section rows(String name, List<String> rows) {
            return new Section(name, rows.size(), rows);
        }

        public static Section comments(String name, List<String> texts) {
            List<String> written = texts.stream().filter(Predicate.not(String::isBlank)).toList();
            return new Section(
                    name,
                    written.size(),
                    written.stream().flatMap(String::lines).map("// "::concat).toList());
        }

        public static List<Section> outcomes(
                String name, String failed, List<? extends Result<String>> results) {
            return List.of(
                    rows(name, results.stream().flatMap(Result::values).toList()),
                    comments(failed, results.stream().flatMap(Result::failures).toList()));
        }

        String counter() {
            return name.toLowerCase(Locale.ROOT) + "=" + count;
        }

        Stream<String> text() {
            return Stream.concat(Stream.of(divider(name)), lines.stream());
        }
    }

    // --- [LINES]

    public static String divider(String name) {
        return StringUtils.rightPad(subdivider(name) + " ", 90, '-');
    }

    public static String subdivider(String name) {
        return "// --- [" + name + "]";
    }

    public String write(Path out) throws IOException {
        String counts =
                Stream.concat(
                                sections.stream().map(Section::counter),
                                Stream.of(arguments)
                                        .filter(Predicate.not(List::isEmpty))
                                        .map(each -> "args=" + String.join(" ", each)))
                        .collect(Collectors.joining(" "));
        Iterable<String> lines =
                () ->
                        Stream.concat(
                                        Stream.of(
                                                divider("INDEX"),
                                                "// %s %s %s"
                                                        .formatted(
                                                                program.getName(),
                                                                program.getLanguageID(),
                                                                counts)),
                                        sections.stream().flatMap(Section::text))
                                .iterator();
        Files.createDirectories(out.toAbsolutePath().getParent());
        Files.write(out, lines);
        return "Wrote %s %s".formatted(out, counts);
    }
}
