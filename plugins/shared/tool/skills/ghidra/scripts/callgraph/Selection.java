package callgraph;

import module java.base;

import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;

import headless.Result;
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
                        .collect(
                                Collectors.partitioningBy(
                                        argument -> Setting.of(argument).isPresent()));
        Result<List<Map<Setting, Integer>>> settings =
                Result.all(
                        forms.get(true).stream()
                                .map(argument ->
                                        Setting.of(argument)
                                                .orElseThrow()
                                                .assign(argument, script, accepted)));
        Result<List<List<Function>>> seeds =
                Result.all(
                        Stream.concat(
                                usage.<List<Function>>require(!forms.get(false).isEmpty(), "seed"),
                                forms.get(false).stream()
                                        .map(argument -> Seed.functions(argument, program))));
        return usage.values(
                        Stream.of(
                                settings.zip(
                                        seeds,
                                        (assigned, found) ->
                                                new Selection(
                                                        out,
                                                        found.stream()
                                                                .flatMap(List::stream)
                                                                .distinct()
                                                                .toList(),
                                                        assigned.stream()
                                                                .collect(
                                                                        () -> new EnumMap<>(Setting.class),
                                                                        Map::putAll,
                                                                        Map::putAll),
                                                        arguments))))
                .getFirst();
    }

    // --- [VALUES]

    public int read(Setting setting) {
        return setting.read(settings);
    }
}
