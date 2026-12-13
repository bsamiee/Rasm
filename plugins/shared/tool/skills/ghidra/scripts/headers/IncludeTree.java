package headers;

import module java.base;

import com.google.common.collect.ImmutableMap;
import com.google.common.collect.Maps;
import com.google.common.collect.Sets;
import com.google.common.collect.Streams;

import ghidra.app.util.cparser.C.CParserUtils;

import headless.Fault;
import headless.Result;

// --- [SERVICES] ------------------------------------------------------------------------

public record IncludeTree(List<Path> roots, Path overlay) {
    private static final Pattern DIRECTIVE =
            Pattern.compile(
                    "(?m)^[ \\t]*#[ \\t]*(?:include(?:_next)?|import)[ \\t]*([<\"])([^>\"\\r\\n]+)[>\"]");

    private static final Pattern HAS_INCLUDE =
            Pattern.compile("__has_include(_next)?\\s*\\(\\s*[<\"]([^>\"]+)[>\"]\\s*\\)");

    private static final Pattern SCOPED_CONDITION =
            Pattern.compile("(?m)^(\\s*#\\s*(?:el)?if)\\b.*::.*$");

    public record Overlay(ImmutableMap<Path, Path> sources, List<Fault> faults) {}

    private record Source(Path file, String text, List<Path> includes, Set<Path> siblings) {}

    private record Resolved(Path file, boolean sibling) {}

    // --- [PATHS]

    public Stream<Path> searchPath() {
        return Streams.mapWithIndex(roots.stream(), (root, index) -> List.of(layer(index), root))
                .flatMap(List::stream);
    }

    private Path layer(long index) {
        return overlay.resolve(Long.toString(index));
    }

    private OptionalInt root(Path file) {
        return IntStream.range(0, roots.size())
                .filter(index -> file.startsWith(roots.get(index)))
                .findFirst();
    }

    // --- [CLOSURE]

    public Overlay write(List<Path> headers) {
        Set<Path> seen = new HashSet<>(headers);
        List<Result<Source>> read =
                Stream.iterate(
                                headers.stream().distinct().map(this::read).toList(),
                                Predicate.not(List::isEmpty),
                                frontier ->
                                        frontier.stream()
                                                .flatMap(Result::values)
                                                .flatMap(source -> source.includes().stream())
                                                .filter(seen::add)
                                                .map(this::read)
                                                .toList())
                        .flatMap(List::stream)
                        .toList();
        ImmutableMap<Path, Source> sources =
                Maps.uniqueIndex(read.stream().flatMap(Result::values).iterator(), Source::file);
        ImmutableMap<Path, String> patched =
                Maps.toMap(
                        sources.keySet().stream().filter(file -> root(file).isPresent()).toList(),
                        file -> patch(sources.get(file)));
        Set<Path> copied =
                Stream.iterate(
                                patched.keySet().stream()
                                        .filter(file -> !patched.get(file).equals(sources.get(file).text()))
                                        .collect(Collectors.toUnmodifiableSet()),
                                closed ->
                                        patched.keySet().stream()
                                                .filter(file ->
                                                        closed.contains(file)
                                                                || !Sets.intersection(
                                                                                sources.get(file).siblings(), closed)
                                                                        .isEmpty()
                                                                || closed.stream()
                                                                        .anyMatch(member ->
                                                                                sources.get(member)
                                                                                        .siblings()
                                                                                        .contains(file)))
                                                .collect(Collectors.toUnmodifiableSet()))
                        .gather(Gatherers.windowSliding(2))
                        .filter(pair -> pair.getFirst().equals(pair.getLast()))
                        .findFirst()
                        .orElseThrow()
                        .getFirst();
        List<Result<Path>> written =
                copied.stream()
                        .map(file -> copy(file, patched.get(file)))
                        .toList();
        return new Overlay(
                Maps.toMap(
                        headers,
                        header ->
                                copied.contains(header)
                                        ? target(header, root(header).orElseThrow())
                                        : header),
                Stream.concat(read.stream(), written.stream())
                        .flatMap(Result::faults)
                        .toList());
    }

    private Result<Source> read(Path file) {
        return Result.attempt(
                        () -> Files.readString(file, StandardCharsets.ISO_8859_1), IOException.class)
                .mapFaults(fault -> new Fault.Within("Header", file, fault))
                .map(text -> {
                    List<Resolved> resolved =
                            DIRECTIVE.matcher(text)
                                    .results()
                                    .flatMap(directive -> resolve(file, directive).stream())
                                    .toList();
                    return new Source(
                            file,
                            text,
                            resolved.stream().map(Resolved::file).toList(),
                            resolved.stream()
                                    .filter(Resolved::sibling)
                                    .map(Resolved::file)
                                    .collect(Collectors.toUnmodifiableSet()));
                });
    }

    private Optional<Resolved> resolve(Path file, MatchResult directive) {
        String name = directive.group(2).strip();
        Path directory = file.getParent();
        return Stream.concat(roots.stream(), Stream.ofNullable(directory))
                .flatMap(parent ->
                        Stream.of(parent.resolve(name), parent.resolve(Path.of(name).getFileName()))
                                .map(Path::normalize)
                                .map(candidate ->
                                        new Resolved(
                                                candidate,
                                                "\"".equals(directive.group(1))
                                                        && parent.equals(directory)
                                                        && !roots.contains(directory))))
                .filter(candidate -> !candidate.file().equals(file))
                .filter(candidate -> Files.isRegularFile(candidate.file()))
                .findFirst();
    }

    // --- [REWRITES]

    private String patch(Source source) {
        List<Path> current =
                Stream.concat(roots.stream(), Stream.ofNullable(source.file().getParent())).toList();
        List<Path> later = roots.subList(root(source.file()).orElseThrow() + 1, roots.size());
        String checked =
                HAS_INCLUDE
                        .matcher(source.text())
                        .replaceAll(check -> {
                            List<Path> scope = check.group(1) == null ? current : later;
                            return scope.stream()
                                            .anyMatch(directory ->
                                                    CParserUtils.getFile(directory.toString(), check.group(2))
                                                            != null)
                                    ? "1"
                                    : "0";
                        });
        return SCOPED_CONDITION.matcher(checked).replaceAll("$1 0");
    }

    private Path target(Path file, int index) {
        return layer(index).resolve(roots.get(index).relativize(file));
    }

    private Result<Path> copy(Path file, String text) {
        Path target = target(file, root(file).orElseThrow());
        return Result.attempt(
                        () -> {
                            Files.createDirectories(target.getParent());
                            return Files.writeString(target, text, StandardCharsets.ISO_8859_1);
                        },
                        IOException.class)
                .mapFaults(fault -> new Fault.Within("Overlay", target, fault));
    }
}
