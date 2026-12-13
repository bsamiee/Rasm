package headless;

import module java.base;

import com.google.common.collect.ImmutableListMultimap;

import org.apache.commons.io.file.PathUtils;
import org.apache.commons.lang3.StringUtils;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class ReportScript extends Script {
    @Override
    protected String form() {
        return "<out>";
    }

    protected abstract List<Section> sections(List<String> operands) throws Exception;

    @Override
    protected final String body() throws Exception {
        List<String> args = nonEmpty(List.of(getScriptArgs()), "<out>");
        Path out = Path.of(args.getFirst());
        List<String> operands = args.subList(1, args.size());
        List<Section> sections = sections(operands);
        Stream<String> arguments =
                operands.isEmpty()
                        ? Stream.empty()
                        : Stream.of("args=" + String.join(" ", operands));
        String counts =
                Stream.concat(sections.stream().map(Section::counter), arguments)
                        .collect(Collectors.joining(" "));
        String subject =
                "// %s %s ".formatted(currentProgram.getName(), currentProgram.getLanguageID());
        Stream<String> index = Stream.of(Section.divider("INDEX"), subject + counts);
        PathUtils.createParentDirectories(out);
        Files.write(out, Stream.concat(index, sections.stream().flatMap(Section::text)).toList());
        return "Wrote %s %s".formatted(out, counts);
    }

    // --- [SECTIONS]

    public record Outcome<E extends Enum<E>>(E status, String row) {}

    protected record Section(String name, long count, List<String> lines) {
        public Section(String name, List<String> rows) {
            this(name, rows.size(), rows);
        }

        public static Section comments(String name, Stream<String> texts) {
            return new Section(
                    name, texts.filter(Predicate.not(String::isBlank)).map("// "::concat).toList());
        }

        @SafeVarargs
        public static Section faults(String name, List<Fault>... faults) {
            return comments(name, Arrays.stream(faults).flatMap(List::stream).map(Fault::text));
        }

        public static <E extends Enum<E>> Stream<Section> byStatus(
                Class<E> statuses, List<Outcome<E>> outcomes) {
            ImmutableListMultimap<E, String> rows =
                    outcomes.stream()
                            .collect(
                                    ImmutableListMultimap.toImmutableListMultimap(
                                            Outcome::status, Outcome::row));
            return Arrays.stream(statuses.getEnumConstants())
                    .map(status -> new Section(status.name(), rows.get(status)));
        }

        public static String subdivider(String name) {
            return "// --- [" + name + "]";
        }

        private static String divider(String name) {
            return StringUtils.rightPad(subdivider(name) + " ", 90, '-');
        }

        private String counter() {
            return name.toLowerCase(Locale.ROOT) + "=" + count;
        }

        private Stream<String> text() {
            return Stream.concat(Stream.of(divider(name)), lines.stream());
        }
    }
}
