package callgraph;

import module java.base;

import com.google.common.collect.ImmutableListMultimap;
import com.google.common.collect.Iterables;
import com.google.common.primitives.Ints;

import decompilation.Decompilation;

import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;

import headless.Fault;
import headless.Prefixed;
import headless.Result;

import org.apache.commons.lang3.Strings;
import org.apache.commons.lang3.stream.Streams;

// --- [TYPES] ---------------------------------------------------------------------------

public record Selection(
        List<Function> seeds, int callees, int callers, Decompilation.Limits limits) {

    // --- [OPERANDS]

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

        private Result<Operand> assign(Set<Setting> accepted, String text) {
            String reason = "takes integer %s or more".formatted(minimum);
            return Result.cond(
                            accepted.contains(this),
                            operand(text),
                            new Fault.Refused("is not accepted by this script"))
                    .flatMap(operand ->
                            Result.of(
                                    Optional.ofNullable(Ints.tryParse(operand))
                                            .filter(value -> value >= minimum),
                                    new Fault.Refused(reason)))
                    .<Operand>map(value -> new Operand.Assigned(this, value))
                    .mapFaults(fault -> new Fault.Within("Setting", text, fault));
        }
    }

    // --- [SEEDS]

    public enum Seed implements Prefixed {
        ADDRESS("0x", "<hex>"),
        REGEX("re:", "<regex>"),
        STRING("str:", "<needle>"),
        TAG("tag:", "<tag>"),
        NAME("", "<name> | <namespace>::<name>");

        private final String token;
        private final String placeholder;

        Seed(String token, String placeholder) {
            this.token = token;
            this.placeholder = placeholder;
        }

        @Override
        public String prefix() {
            return token;
        }

        public static Result<Address> address(Program program, String text) {
            return Result.ofNullable(
                    program.getAddressFactory().getAddress(text),
                    new Fault.Invalid("Address", text, "does not parse"));
        }

        public static Result<List<Function>> functions(Program program, String text) {
            Seed seed = Prefixed.match(Seed.class, text).orElseThrow();
            return seed.find(program, seed.operand(text))
                    .map(Stream::toList)
                    .flatMap(found ->
                            Result.cond(
                                    !found.isEmpty(),
                                    found,
                                    new Fault.Refused("matches no function")))
                    .mapFaults(fault -> new Fault.Within("Seed", text, fault));
        }

        private Result<Stream<Function>> find(Program program, String operand) {
            return switch (this) {
                case ADDRESS ->
                        address(program, operand)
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

    // --- [USAGE]

    public static String form(Set<Setting> accepted) {
        String settings =
                accepted.stream()
                        .map(setting -> "[%s<%s>]".formatted(setting.prefix(), setting.unit))
                        .collect(Collectors.joining(" "));
        String seeds =
                Arrays.stream(Seed.values())
                        .map(seed -> seed.prefix() + seed.placeholder)
                        .collect(Collectors.joining(" | "));
        return "<seed>... %s\nseed: %s".formatted(settings, seeds);
    }

    // --- [PARSING]

    public static Result<Selection> parse(
            Set<Setting> accepted, Program program, List<String> operands) {
        Result.Parts<Operand> parsed =
                Result.partition(
                        operands.stream()
                                .map(text ->
                                        Prefixed.match(Setting.class, text)
                                                .map(setting -> setting.assign(accepted, text))
                                                .orElseGet(() ->
                                                        Seed.functions(program, text)
                                                                .map(Operand.Seeded::new))));
        List<Function> seeds =
                Streams.instancesOf(Operand.Seeded.class, parsed.values())
                        .flatMap(seeded -> seeded.functions().stream())
                        .distinct()
                        .toList();
        ImmutableListMultimap<Setting, Integer> settings =
                Streams.instancesOf(Operand.Assigned.class, parsed.values())
                        .collect(
                                ImmutableListMultimap.toImmutableListMultimap(
                                        Operand.Assigned::setting, Operand.Assigned::value));
        Stream<Fault> repeated =
                settings.asMap().entrySet().stream()
                        .filter(entry -> entry.getValue().size() > 1)
                        .map(entry ->
                                new Fault.Invalid("Setting", entry.getKey().prefix(), "repeats"));
        Stream<Fault> unseeded =
                seeds.isEmpty()
                        ? Stream.of(new Fault.Refused("Arguments name no seed"))
                        : Stream.empty();
        return Result.unless(
                Stream.of(parsed.faults().stream(), repeated, unseeded)
                        .flatMap(UnaryOperator.identity()),
                () ->
                        new Selection(
                                seeds,
                                Iterables.getFirst(settings.get(Setting.CALLEES), 0),
                                Iterables.getFirst(settings.get(Setting.CALLERS), 0),
                                new Decompilation.Limits(
                                        settings.get(Setting.TIMEOUT).stream().findFirst(),
                                        settings.get(Setting.PAYLOAD).stream().findFirst())));
    }
}
