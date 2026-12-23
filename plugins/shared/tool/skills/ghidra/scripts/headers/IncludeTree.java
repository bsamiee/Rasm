package headers;

import module java.base;

import com.google.common.collect.Streams;
import com.google.common.graph.Traverser;

import ghidra.app.util.cparser.C.CParserUtils;

import headless.Fault;
import headless.Result;

import org.apache.commons.io.file.PathUtils;

// --- [TYPES] ---------------------------------------------------------------------------

public final class IncludeTree {

    // --- [CONSTRUCTION]

    private static final Pattern DIRECTIVE =
            Pattern.compile(
                    "(?m)^[ \\t]*#[ \\t]*(?:include(?:_next)?|import)["
                            + " \\t]*[<\"]([^>\"\\r\\n]+)[>\"]");
    private static final Pattern HAS_INCLUDE =
            Pattern.compile("__has_include(_next)?\\s*\\(\\s*[<\"]([^>\"]+)[>\"]\\s*\\)");
    private static final Pattern SCOPED_CONDITION =
            Pattern.compile("(?m)^(\\s*#\\s*(?:el)?if)\\b.*::.*$");

    private final List<Path> roots;
    private final Path overlay;
    private final Pattern layers;

    public IncludeTree(List<Path> roots, Path overlay) {
        this.roots = roots;
        this.overlay = overlay;
        this.layers = Pattern.compile(Pattern.quote(overlay.toString()) + "/(\\d+)");
    }

    // --- [PATHS]

    public List<Path> searchPath() {
        return Stream.concat(roots.stream().map(this::layer), roots.stream()).toList();
    }

    public Path target(Path file) {
        return roots.stream()
                .filter(file::startsWith)
                .findFirst()
                .map(root -> layer(root).resolve(root.relativize(file)))
                .orElse(file);
    }

    public String original(String text) {
        return layers.matcher(text)
                .replaceAll(layer ->
                        Matcher.quoteReplacement(
                                roots.get(Integer.parseInt(layer.group(1))).toString()));
    }

    private Path layer(Path root) {
        return overlay.resolve(Integer.toString(roots.indexOf(root)));
    }

    private static Stream<Path> found(Stream<Path> directories, String name) {
        return directories
                .map(directory -> CParserUtils.getFile(directory.toString(), name.strip()))
                .filter(Objects::nonNull)
                .map(file -> file.toPath().normalize())
                .filter(Files::isRegularFile);
    }

    private Stream<Path> scope(Path file) {
        return Stream.concat(roots.stream(), Stream.ofNullable(file.getParent()));
    }

    // --- [CLOSURE]

    private record Source(Path file, String text, List<Path> includes) {}

    public Result.Parts<Path> write(List<Path> headers) {
        var sources = new HashMap<Path, Result<Source>>();
        Traverser<Path> tree =
                Traverser.forGraph(file ->
                        switch (sources.computeIfAbsent(file, this::read)) {
                            case Result.Success(var source) -> source.includes();
                            case Result.Failure<Source> _ -> List.of();
                        });
        Result.Parts<Path> copied =
                Result.partition(
                        Streams.stream(tree.breadthFirst(headers))
                                .map(file -> sources.get(file).flatMap(this::copy)));
        List<Path> parsed = headers.stream().filter(copied.values()::contains).toList();
        return new Result.Parts<>(parsed, copied.faults());
    }

    private Result<Source> read(Path file) {
        return Result.attempt(
                        () -> Files.readString(file, StandardCharsets.ISO_8859_1),
                        IOException.class)
                .map(text -> new Source(file, text, includes(file, text)))
                .mapFaults(fault -> new Fault.Within("Header", file, fault));
    }

    private List<Path> includes(Path file, String text) {
        return DIRECTIVE
                .matcher(text)
                .results()
                .flatMap(directive ->
                        found(scope(file), directive.group(1))
                                .filter(Predicate.not(file::equals))
                                .limit(1))
                .toList();
    }

    // --- [REWRITES]

    private Result<Path> copy(Source source) {
        Path file = source.file();
        Path target = target(file);
        return Result.attempt(
                        () -> {
                            if (!target.equals(file)) {
                                PathUtils.createParentDirectories(target);
                                Files.writeString(
                                        target, patch(source), StandardCharsets.ISO_8859_1);
                            }
                            return file;
                        },
                        IOException.class)
                .mapFaults(fault -> new Fault.Within("Overlay", target, fault));
    }

    private String patch(Source source) {
        Path file = source.file();
        String checked =
                HAS_INCLUDE
                        .matcher(source.text())
                        .replaceAll(check -> {
                            Stream<Path> directories =
                                    check.group(1) == null
                                            ? scope(file)
                                            : roots.stream()
                                                    .dropWhile(root -> !file.startsWith(root))
                                                    .skip(1);
                            return found(directories, check.group(2)).findFirst().isPresent()
                                    ? "1"
                                    : "0";
                        });
        return SCOPED_CONDITION.matcher(checked).replaceAll("$1 0");
    }
}
