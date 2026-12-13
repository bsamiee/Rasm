package callgraph;

import module java.base;

import com.google.common.primitives.Ints;

import decompiler.Decompilation;

import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;

import headless.Fault;
import headless.Prefixed;
import headless.Result;
import headless.Script;

import org.apache.commons.lang3.Strings;
import org.apache.commons.lang3.stream.Streams;

// --- [MODELS] --------------------------------------------------------------------------

public record Selection(
        List<Function> seeds, int callees, int callers, Decompilation.Limits limits) {
    private sealed interface Operand {
        record Assigned(Setting setting, int value) implements Operand {}

        record Seeded(List<Function> functions) implements Operand {}
    }

    // --- [SETTINGS]

    public enum Setting implements Prefixed {
        CALLERS("depth", 0),
        CALLEES("depth", 0),
        TIMEOUT("seconds", 1),
        PAYLOAD("megabytes", 1);

        private final String unit;
        private final int minimum;

        Setting(String unit, int minimum) {
            this.unit = unit;
            this.minimum = minimum;
        }

        @Override
        public String prefix() {
            return name().toLowerCase(Locale.ROOT) + "=";
        }

        private Result<Operand> assign(String text) {
            String reason = "takes integer %s or more".formatted(minimum);
            return Result.of(
                            Optional.ofNullable(Ints.tryParse(operand(text)))
                                    .filter(value -> value >= minimum),
                            new Fault.Invalid("Setting", text, reason))
                    .map(value -> new Operand.Assigned(this, value));
        }
    }

    // --- [SEEDS]

    public enum Seed implements Prefixed {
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

        @Override
        public String prefix() {
            return prefix;
        }

        public static Result<List<Function>> functions(Program program, String text) {
            Seed seed = Prefixed.match(EnumSet.allOf(Seed.class), text).orElseThrow();
            return seed.find(program, seed.operand(text))
                    .map(Stream::toList)
                    .flatMap(found ->
                            Result.cond(
                                    !found.isEmpty(),
                                    () -> found,
                                    new Fault.Refused("matches no function")))
                    .mapFaults(fault -> new Fault.Within("Seed", text, fault));
        }

        private Result<Stream<Function>> find(Program program, String operand) {
            return switch (this) {
                case ADDRESS ->
                        Script.address(program, operand)
                                .map(address ->
                                        Stream.ofNullable(
                                                program.getListing()
                                                        .getFunctionContaining(address)));
                case REGEX ->
                        Result.attempt(
                                        () -> Pattern.compile(operand).asPredicate(),
                                        PatternSyntaxException.class)
                                .map(test -> named(program, test));
                case STRING ->
                        new Result.Success<>(
                                Functions.strings(program)
                                        .filter(data ->
                                                data.getValue() instanceof String value
                                                        && Strings.CI.contains(value, operand))
                                        .flatMap(Functions::referrers)
                                        .distinct());
                case TAG ->
                        new Result.Success<>(
                                Functions.internal(program)
                                        .filter(function ->
                                                function.getTags().stream()
                                                        .anyMatch(tag ->
                                                                tag.getName().equals(operand))));
                case NAME -> new Result.Success<>(named(program, operand::equals));
            };
        }

        private static Stream<Function> named(Program program, Predicate<String> test) {
            return Functions.internal(program)
                    .filter(function ->
                            test.test(function.getName(true)) || test.test(function.getName()));
        }
    }

    // --- [PARSING]

    public static String form(Set<Setting> accepted) {
        String settings =
                accepted.stream()
                        .map(setting -> "[%s<%s>]".formatted(setting.prefix(), setting.unit))
                        .collect(Collectors.joining(" "));
        String seeds =
                Arrays.stream(Seed.values())
                        .map(seed -> seed.prefix + seed.placeholder)
                        .collect(Collectors.joining(" | "));
        return "<seed>... %s\nseed: %s".formatted(settings, seeds);
    }

    public static Result<Selection> parse(
            Set<Setting> accepted, Program program, List<String> operands) {
        Stream<Result<Operand>> parsed =
                operands.stream()
                        .map(text ->
                                Prefixed.match(accepted, text)
                                        .map(setting -> setting.assign(text))
                                        .orElseGet(() ->
                                                Seed.functions(program, text)
                                                        .map(Operand.Seeded::new)));
        return Result.all(parsed).flatMap(Selection::of);
    }

    private static Result<Selection> of(List<Operand> operands) {
        List<Function> seeds =
                Streams.instancesOf(Operand.Seeded.class, operands)
                        .flatMap(seeded -> seeded.functions().stream())
                        .distinct()
                        .toList();
        Stream<Operand.Assigned> assigned = Streams.instancesOf(Operand.Assigned.class, operands);
        return Result.keyed("Setting", assigned, Operand.Assigned::setting, Operand.Assigned::value)
                .flatMap(settings ->
                        Result.cond(
                                !seeds.isEmpty(),
                                () -> of(seeds, settings),
                                new Fault.Refused("Arguments name no seed")));
    }

    private static Selection of(List<Function> seeds, Map<Setting, Integer> settings) {
        var limits =
                new Decompilation.Limits(
                        Optional.ofNullable(settings.get(Setting.TIMEOUT)),
                        Optional.ofNullable(settings.get(Setting.PAYLOAD)));
        return new Selection(
                seeds,
                settings.getOrDefault(Setting.CALLEES, 0),
                settings.getOrDefault(Setting.CALLERS, 0),
                limits);
    }
}
