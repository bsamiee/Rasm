package headless;

import module java.base;

import com.google.common.primitives.Ints;

import ghidra.app.decompiler.DecompileOptions;
import ghidra.program.model.address.Address;
import ghidra.program.model.data.StringDataInstance;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.FunctionTag;
import ghidra.program.model.listing.Program;
import ghidra.program.util.DefinedDataIterator;

import org.apache.commons.lang3.Strings;

import util.CollectionUtils;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class Arguments {

    // --- [USAGE]

    public record Usage(String script, String form) {
        public <T> List<T> values(Stream<Report.Result<T>> results) {
            return switch (Report.all(results)) {
                case Report.Success(var values) -> values;
                case Report.Failure(var cause) ->
                        throw new IllegalArgumentException(
                                "%s\nusage: %s %s".formatted(cause, script, form));
            };
        }

        public <T> Stream<Report.Result<T>> require(boolean present, String noun) {
            return present
                    ? Stream.empty()
                    : Stream.of(new Report.Failure<>("Arguments name no " + noun));
        }

        public Path out(String... args) {
            return values(
                            Stream.concat(
                                    Arrays.stream(args)
                                            .limit(1)
                                            .map(Path::of)
                                            .map(Report.Success::new),
                                    require(args.length > 0, form.split(" ", 2)[0])))
                    .getFirst();
        }

        public Path only(String... args) {
            return values(
                            Stream.concat(
                                    Stream.of(new Report.Success<>(out(args))),
                                    operands(args).stream()
                                            .map(argument ->
                                                    new Report.Failure<>(
                                                            "Argument `%s` follows the output path"
                                                                    .formatted(argument)))))
                    .getFirst();
        }

        public List<String> operands(String... args) {
            return Arrays.asList(args).subList(Math.min(1, args.length), args.length);
        }
    }

    // --- [OPERANDS]

    public enum Setting {
        CALLERS("depth", 0, 0),
        CALLEES("depth", 0, 0),
        TIMEOUT("seconds", DecompileOptions.SUGGESTED_DECOMPILE_TIMEOUT_SECS, 1),
        PAYLOAD("megabytes", DecompileOptions.SUGGESTED_MAX_PAYLOAD_BYTES, 1);

        final String unit;
        final int defaultValue;
        final int minimum;

        Setting(String unit, int defaultValue, int minimum) {
            this.unit = unit;
            this.defaultValue = defaultValue;
            this.minimum = minimum;
        }

        String label() {
            return name().toLowerCase(Locale.ROOT);
        }

        String key() {
            return label() + "=";
        }

        String usage() {
            return "[%s<%s>]".formatted(key(), unit);
        }

        public int read(Map<Setting, Integer> settings) {
            return settings.getOrDefault(this, defaultValue);
        }

        static Optional<Setting> of(String argument) {
            return Arrays.stream(values())
                    .filter(setting -> argument.startsWith(setting.key()))
                    .findFirst();
        }

        Report.Result<Operand> assign(String argument, String script, Set<Setting> accepted) {
            return accepted.contains(this)
                    ? Optional.ofNullable(Ints.tryParse(argument.substring(key().length())))
                            .filter(count -> count >= minimum)
                            .map(count -> new Operand(List.of(), Map.of(this, count)))
                            .<Report.Result<Operand>>map(Report.Success::new)
                            .orElseGet(() ->
                                    new Report.Failure<>(
                                            "Setting `%s` takes integer %s or more"
                                                    .formatted(argument, minimum)))
                    : new Report.Failure<>(
                            "Script `%s` takes no setting `%s`".formatted(script, label()));
        }
    }

    enum Seed {
        ADDRESS("0x", "<hex>"),
        REGEX("re:", "<regex>"),
        STRING("str:", "<needle>"),
        TAG("tag:", "<tag>"),
        NAME("", "<name> | <namespace>::<name>");

        final String prefix;
        final String placeholder;

        Seed(String prefix, String placeholder) {
            this.prefix = prefix;
            this.placeholder = placeholder;
        }

        String usage() {
            return prefix + placeholder;
        }

        Report.Result<List<Function>> find(String text, Program program) {
            return switch (this) {
                case ADDRESS ->
                        switch (program.getAddressFactory().getAddress(text)) {
                            case null -> new Report.Failure<>("names no address");
                            case Address address ->
                                    new Report.Success<>(
                                            Stream.ofNullable(
                                                            program.getFunctionManager()
                                                                    .getFunctionContaining(address))
                                                    .toList());
                        };
                case REGEX -> {
                    try {
                        yield new Report.Success<>(
                                named(Pattern.compile(text).asPredicate(), program));
                    } catch (PatternSyntaxException exception) {
                        yield new Report.Failure<>(
                                "did not parse (%s)".formatted(exception.getDescription()));
                    }
                }
                case STRING ->
                        new Report.Success<>(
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
                            case null -> new Report.Failure<>("names no function tag");
                            case FunctionTag tag ->
                                    new Report.Success<>(
                                            Functions.internal(program)
                                                    .filter(function ->
                                                            function.getTags().contains(tag))
                                                    .toList());
                        };
                case NAME -> new Report.Success<>(named(text::equals, program));
            };
        }

        private static List<Function> named(Predicate<String> test, Program program) {
            return Functions.internal(program)
                    .filter(function ->
                            test.test(function.getName(true)) || test.test(function.getName()))
                    .toList();
        }
    }

    record Operand(List<Function> seeds, Map<Setting, Integer> settings) {}

    public record Request(
            Path out,
            List<Function> seeds,
            Map<Setting, Integer> settings,
            List<String> arguments) {}

    private Arguments() {}

    // --- [PARSING]

    public static Report.Result<List<Function>> functions(String seed, Program program) {
        Seed form =
                Arrays.stream(Seed.values())
                        .filter(each -> seed.startsWith(each.prefix))
                        .findFirst()
                        .orElseThrow();
        return switch (form.find(seed.substring(form.prefix.length()), program)) {
            case Report.Success(var found) when found.isEmpty() ->
                    new Report.Failure<>("Seed `%s` matches no function".formatted(seed));
            case Report.Success<List<Function>> found -> found;
            case Report.Failure(var cause) ->
                    new Report.Failure<>("Seed `%s` %s".formatted(seed, cause));
        };
    }

    public static Request parse(
            String script, Set<Setting> accepted, Program program, String... args) {
        var usage =
                new Usage(
                        script,
                        "<out> <seed>... %s\nseed: %s"
                                .formatted(
                                        accepted.stream()
                                                .map(Setting::usage)
                                                .collect(Collectors.joining(" ")),
                                        Arrays.stream(Seed.values())
                                                .map(Seed::usage)
                                                .collect(Collectors.joining(" | "))));
        Path out = usage.out(args);
        List<String> arguments = usage.operands(args);
        Stream<Report.Result<Operand>> results =
                arguments.stream()
                        .map(argument ->
                                Setting.of(argument)
                                        .map(setting -> setting.assign(argument, script, accepted))
                                        .orElseGet(() ->
                                                functions(argument, program)
                                                        .map(found ->
                                                                new Operand(found, Map.of()))));
        List<Operand> operands =
                usage.values(
                        Stream.concat(
                                results,
                                usage.require(
                                        arguments.stream()
                                                .map(Setting::of)
                                                .anyMatch(Optional::isEmpty),
                                        "seed")));
        return new Request(
                out,
                operands.stream().map(Operand::seeds).flatMap(List::stream).distinct().toList(),
                operands.stream()
                        .map(Operand::settings)
                        .collect(() -> new EnumMap<>(Setting.class), Map::putAll, Map::putAll),
                arguments);
    }
}
