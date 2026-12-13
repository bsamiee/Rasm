package headless;

import module java.base;

import ghidra.program.model.listing.Program;

import org.apache.commons.lang3.StringUtils;

// --- [MODELS] --------------------------------------------------------------------------

public record Report(String program, List<Report.Section> sections, List<String> arguments) {
    public Report(Program program, List<Section> sections, List<String> arguments) {
        this("%s %s".formatted(program.getName(), program.getLanguageID()), sections, arguments);
    }

    public Report(Program program, List<Section> sections) {
        this(program, sections, List.of());
    }

    // --- [SECTIONS]

    public record Section(String name, long count, List<String> lines) {
        public static Section rows(String name, List<String> rows) {
            return new Section(name, rows.size(), rows);
        }

        public static Section comments(String name, List<String> texts) {
            return rows(
                    name,
                    texts.stream()
                            .filter(Predicate.not(String::isBlank))
                            .map("// "::concat)
                            .toList());
        }

        public static Section faults(String name, Stream<Fault> faults) {
            return comments(name, faults.map(Fault::text).toList());
        }

        public static List<Section> outcomes(
                String name, String failed, Collection<? extends Result<String>> results) {
            return List.of(
                    rows(name, results.stream().flatMap(Result::values).toList()),
                    faults(failed, results.stream().flatMap(Result::faults)));
        }

        public static <E extends Enum<E>> List<Section> byStatus(
                Class<E> statuses, Collection<Outcome<E>> outcomes) {
            Map<E, List<String>> grouped =
                    outcomes.stream()
                            .collect(
                                    Collectors.groupingBy(
                                            Outcome::status,
                                            () -> new EnumMap<>(statuses),
                                            Collectors.mapping(
                                                    Outcome::row, Collectors.toUnmodifiableList())));
            return EnumSet.allOf(statuses).stream()
                    .map(status -> rows(status.name(), grouped.getOrDefault(status, List.of())))
                    .toList();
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
                                arguments.isEmpty()
                                        ? Stream.empty()
                                        : Stream.of("args=" + String.join(" ", arguments)))
                        .collect(Collectors.joining(" "));
        List<String> lines =
                Stream.concat(
                                Stream.of(divider("INDEX"), "// %s %s".formatted(program, counts)),
                                sections.stream().flatMap(Section::text))
                        .toList();
        Files.createDirectories(out.toAbsolutePath().getParent());
        Files.write(out, lines);
        return "Wrote %s %s".formatted(out, counts);
    }
}
