package callgraph;

import module java.base;

import ghidra.program.model.data.StringDataInstance;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.program.util.DefinedDataIterator;

import headless.Fault;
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

    public record Query(Seed seed, String operand) {
        public String text() {
            return seed.prefix + operand;
        }

        public Result<List<Function>> functions(Program program) {
            return seed.find(this, program)
                    .flatMap(found ->
                            Result.cond(
                                    !found.isEmpty(),
                                    () -> found,
                                    () -> new Fault.Invalid("Seed", text(), "matches no function")));
        }
    }

    // --- [FORMS]

    static String usage() {
        return Arrays.stream(values())
                .map(seed -> seed.prefix + seed.placeholder)
                .collect(Collectors.joining(" | "));
    }

    public static Query parse(String text) {
        Seed seed =
                Arrays.stream(values())
                        .filter(each -> text.startsWith(each.prefix))
                        .findFirst()
                        .orElseThrow();
        return new Query(seed, text.substring(seed.prefix.length()));
    }

    // --- [RESOLUTION]

    private Result<List<Function>> find(Query query, Program program) {
        String operand = query.operand();
        return switch (this) {
            case ADDRESS ->
                    Result.ofNullable(
                                    program.getAddressFactory().getAddress(operand),
                                    () -> new Fault.Invalid("Seed", query.text(), "names no address"))
                            .map(address ->
                                    Stream.ofNullable(
                                                    program.getFunctionManager()
                                                            .getFunctionContaining(address))
                                            .toList());
            case REGEX ->
                    Result.attempt(
                                    () -> Pattern.compile(operand).asPredicate(),
                                    PatternSyntaxException.class)
                            .mapFaults(fault -> new Fault.Within("Seed", query.text(), fault))
                            .map(test -> named(test, program));
            case STRING ->
                    new Result.Success<>(
                            CollectionUtils.asStream(
                                            DefinedDataIterator.byDataInstance(
                                                    program, StringDataInstance::isString))
                                    .filter(data ->
                                            data.getValue() instanceof String value
                                                    && Strings.CI.contains(value, operand))
                                    .flatMap(Functions::referrers)
                                    .distinct()
                                    .toList());
            case TAG ->
                    Result.ofNullable(
                                    program.getFunctionManager()
                                            .getFunctionTagManager()
                                            .getFunctionTag(operand),
                                    () -> new Fault.Invalid("Seed", query.text(), "names no function tag"))
                            .map(tag ->
                                    Functions.internal(program)
                                            .filter(function -> function.getTags().contains(tag))
                                            .toList());
            case NAME -> new Result.Success<>(named(operand::equals, program));
        };
    }

    private static List<Function> named(Predicate<String> test, Program program) {
        return Functions.internal(program)
                .filter(function ->
                        test.test(function.getName(true)) || test.test(function.getName()))
                .toList();
    }
}
