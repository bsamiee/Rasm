package headers;

import module java.base;

import ghidra.app.util.cparser.C.CParserUtils;

import org.apache.commons.io.function.Uncheck;

// --- [SERVICES] ------------------------------------------------------------------------

public record IncludeTree(List<Path> roots, Path overlay) {
    private static final Pattern DIRECTIVE =
            Pattern.compile(
                    "(?m)^[ \\t]*#[ \\t]*(?:include(?:_next)?|import)["
                        + " \\t]*[<\"]([^>\"\\r\\n]+)[>\"]");

    private static final Pattern HAS_INCLUDE =
            Pattern.compile("__has_include(_next)?\\s*\\(\\s*[<\"]([^>\"]+)[>\"]\\s*\\)");

    private static final Pattern SCOPED_CONDITION =
            Pattern.compile("(?m)^(\\s*#\\s*(?:el)?if)\\b.*::.*$");

    record Source(Path file, String text) {}

    record Copy(Path file, Path target) {}

    // --- [PATHS]

    public Stream<Path> searchPath() {
        return IntStream.range(0, roots.size())
                .boxed()
                .flatMap(index -> Stream.of(layer(index), roots.get(index)));
    }

    private Path layer(int index) {
        return overlay.resolve(Integer.toString(index));
    }

    private OptionalInt root(Path file) {
        return IntStream.range(0, roots.size())
                .filter(index -> file.startsWith(roots.get(index)))
                .findFirst();
    }

    // --- [CLOSURE]

    public Map<Path, Path> write(List<Path> headers) {
        Set<Path> seen = new HashSet<>(headers);
        List<Source> sources =
                Stream.iterate(
                                headers.stream().distinct().map(IncludeTree::read).toList(),
                                Predicate.not(List::isEmpty),
                                frontier ->
                                        frontier.stream()
                                                .flatMap(this::includes)
                                                .filter(seen::add)
                                                .map(IncludeTree::read)
                                                .toList())
                        .flatMap(List::stream)
                        .toList();
        Map<Path, Path> copies =
                sources.stream()
                        .flatMap(source ->
                                root(source.file()).stream()
                                        .boxed()
                                        .flatMap(index -> copy(source, index).stream()))
                        .collect(Collectors.toUnmodifiableMap(Copy::file, Copy::target));
        return headers.stream()
                .collect(
                        Collectors.toMap(
                                header -> header,
                                header -> copies.getOrDefault(header, header),
                                (first, _) -> first,
                                LinkedHashMap::new));
    }

    private static Source read(Path file) {
        return new Source(
                file, Uncheck.apply(Files::readString, file, StandardCharsets.ISO_8859_1));
    }

    private Stream<Path> includes(Source source) {
        Path directory = source.file().getParent();
        return DIRECTIVE
                .matcher(source.text())
                .results()
                .map(directive -> directive.group(1).strip())
                .flatMap(name ->
                        Stream.concat(roots.stream(), Stream.ofNullable(directory))
                                .flatMap(parent ->
                                        Stream.of(
                                                parent.resolve(name),
                                                parent.resolve(Path.of(name).getFileName())))
                                .map(Path::normalize)
                                .filter(candidate -> !candidate.equals(source.file()))
                                .filter(Files::isRegularFile)
                                .limit(1));
    }

    // --- [REWRITES]

    private Optional<Copy> copy(Source source, int index) {
        Path file = source.file();
        List<Path> current =
                Stream.concat(roots.stream(), Stream.ofNullable(file.getParent())).toList();
        List<Path> later = roots.subList(index + 1, roots.size());
        String checked =
                HAS_INCLUDE
                        .matcher(source.text())
                        .replaceAll(check ->
                                (check.group(1) == null ? current : later)
                                                .stream()
                                                        .anyMatch(directory ->
                                                                CParserUtils.getFile(
                                                                                directory
                                                                                        .toString(),
                                                                                check.group(2))
                                                                        != null)
                                        ? "1"
                                        : "0");
        String patched = SCOPED_CONDITION.matcher(checked).replaceAll("$1 0");
        Path target = layer(index).resolve(roots.get(index).relativize(file));
        return Optional.of(patched)
                .filter(Predicate.not(source.text()::equals))
                .map(text -> {
                    Uncheck.accept(Files::createDirectories, target.getParent());
                    Uncheck.accept(Files::writeString, target, text, StandardCharsets.ISO_8859_1);
                    return new Copy(file, target);
                });
    }
}
