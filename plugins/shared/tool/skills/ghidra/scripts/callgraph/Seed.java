package callgraph;

import module java.base;

import ghidra.program.model.address.Address;
import ghidra.program.model.data.StringDataInstance;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.FunctionTag;
import ghidra.program.model.listing.Program;
import ghidra.program.util.DefinedDataIterator;

import headless.Result;

import org.apache.commons.lang3.Strings;

import util.CollectionUtils;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Seed {
    ADDRESS("0x", "<hex>"),
    REGEX("re:", "<regex>"),
    STRING("str:", "<needle>"),
    TAG("tag:", "<tag>"),
    NAME("", "<name> | <namespace>::<name>");

    private final String prefix;
    private final String placeholder;

    Seed(String prefix, String placeholder) {
        this.prefix = prefix;
        this.placeholder = placeholder;
    }

    // --- [FORMS]

    static String usage() {
        return Arrays.stream(values())
                .map(seed -> seed.prefix + seed.placeholder)
                .collect(Collectors.joining(" | "));
    }

    public static Seed of(String text) {
        return Arrays.stream(values())
                .filter(seed -> text.startsWith(seed.prefix))
                .findFirst()
                .orElse(NAME);
    }

    // --- [RESOLUTION]

    public static Result<List<Function>> functions(String text, Program program) {
        Seed seed = of(text);
        return seed.find(text.substring(seed.prefix.length()), program)
                .mapFailure(cause -> "Seed `%s` %s".formatted(text, cause))
                .flatMap(found ->
                        found.isEmpty()
                                ? new Result.Failure<>(
                                        "Seed `%s` matches no function".formatted(text))
                                : new Result.Success<>(found));
    }

    private Result<List<Function>> find(String text, Program program) {
        return switch (this) {
            case ADDRESS ->
                    switch (program.getAddressFactory().getAddress(text)) {
                        case null -> new Result.Failure<>("names no address");
                        case Address address ->
                                new Result.Success<>(
                                        Stream.ofNullable(
                                                        program.getFunctionManager()
                                                                .getFunctionContaining(address))
                                                .toList());
                    };
            case REGEX -> {
                try {
                    yield new Result.Success<>(named(Pattern.compile(text).asPredicate(), program));
                } catch (PatternSyntaxException exception) {
                    yield new Result.Failure<>(
                            "did not parse (%s)".formatted(exception.getDescription()));
                }
            }
            case STRING ->
                    new Result.Success<>(
                            CollectionUtils.asStream(
                                            DefinedDataIterator.byDataInstance(
                                                    program, StringDataInstance::isString))
                                    .filter(data ->
                                            data.getValue() instanceof String value
                                                    && Strings.CI.contains(value, text))
                                    .flatMap(Functions::referrers)
                                    .distinct()
                                    .toList());
            case TAG ->
                    switch (program.getFunctionManager()
                            .getFunctionTagManager()
                            .getFunctionTag(text)) {
                        case null -> new Result.Failure<>("names no function tag");
                        case FunctionTag tag ->
                                new Result.Success<>(
                                        Functions.internal(program)
                                                .filter(function ->
                                                        function.getTags().contains(tag))
                                                .toList());
                    };
            case NAME -> new Result.Success<>(named(text::equals, program));
        };
    }

    private static List<Function> named(Predicate<String> test, Program program) {
        return Functions.internal(program)
                .filter(function ->
                        test.test(function.getName(true)) || test.test(function.getName()))
                .toList();
    }
}
