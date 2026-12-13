package callgraph;

import module java.base;

import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;

import headless.Setting;
import headless.Usage;

// --- [MODELS] --------------------------------------------------------------------------

public record Selection(
        Path out, List<Function> seeds, Map<Setting, Integer> settings, List<String> arguments) {

    // --- [PARSING]

    public static Selection parse(
            String script, Set<Setting> accepted, Program program, String... args) {
        var usage =
                new Usage(
                        script,
                        "<out> <seed>... %s\nseed: %s"
                                .formatted(
                                        accepted.stream()
                                                .map(Setting::usage)
                                                .collect(Collectors.joining(" ")),
                                        Seed.usage()));
        Path out = usage.out(args);
        List<String> arguments = usage.operands(args);
        Map<Boolean, List<String>> forms =
                arguments.stream()
                        .collect(Collectors.partitioningBy(argument -> Setting.of(argument).isPresent()));
        List<Map<Setting, Integer>> settings =
                usage.values(
                        forms.get(true).stream()
                                .map(argument ->
                                        Setting.of(argument)
                                                .orElseThrow()
                                                .assign(argument, script, accepted)));
        List<List<Function>> seeds =
                usage.values(
                        Stream.concat(
                                usage.require(!forms.get(false).isEmpty(), "seed"),
                                forms.get(false).stream()
                                        .map(argument -> Seed.functions(argument, program))));
        return new Selection(
                out,
                seeds.stream().flatMap(List::stream).distinct().toList(),
                settings.stream()
                        .collect(() -> new EnumMap<>(Setting.class), Map::putAll, Map::putAll),
                arguments);
    }

    // --- [VALUES]

    public int read(Setting setting) {
        return setting.read(settings);
    }
}
