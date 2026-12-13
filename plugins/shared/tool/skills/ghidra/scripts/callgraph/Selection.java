package callgraph;

import module java.base;

import decompiler.Limits;

import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;

import headless.Result;
import headless.Setting;
import headless.Usage;

import org.apache.commons.lang3.stream.Streams;

// --- [MODELS] --------------------------------------------------------------------------

public record Selection(
        Path out,
        List<Function> seeds,
        int callees,
        int callers,
        Limits limits,
        List<String> arguments) {
    private sealed interface Operand {
        record Assigned(Setting.Assignment assignment) implements Operand {}

        record Seeded(List<Function> functions) implements Operand {}
    }

    // --- [PARSING]

    public static Selection parse(
            String script, Set<Setting> accepted, Program program, String... args) {
        var usage =
                new Usage(
                        script,
                        "out",
                        "<seed>... %s\nseed: %s"
                                .formatted(
                                        accepted.stream()
                                                .map(Setting::usage)
                                                .collect(Collectors.joining(" ")),
                                        Seed.usage()));
        Usage.Operands operands = usage.split(args);
        List<Operand> parsed =
                usage.values(
                        operands.rest().stream()
                                .map(argument ->
                                        Setting.of(argument)
                                                .map(setting ->
                                                        setting.assign(argument, script, accepted)
                                                                .<Operand>map(Operand.Assigned::new))
                                                .orElseGet(() ->
                                                        Seed.parse(argument)
                                                                .functions(program)
                                                                .<Operand>map(Operand.Seeded::new))));
        List<Function> seeds =
                usage.value(
                        Usage.nonEmpty(
                                Streams.instancesOf(Operand.Seeded.class, parsed)
                                        .flatMap(seeded -> seeded.functions().stream())
                                        .distinct()
                                        .toList(),
                                "seed"));
        Map<Setting, Integer> settings =
                usage.value(
                        Result.attempt(
                                () -> Streams.instancesOf(Operand.Assigned.class, parsed)
                                        .map(Operand.Assigned::assignment)
                                        .collect(
                                                Collectors.toMap(
                                                        Setting.Assignment::setting,
                                                        Setting.Assignment::value)),
                                IllegalStateException.class));
        return new Selection(
                operands.out(),
                seeds,
                settings.getOrDefault(Setting.CALLEES, 0),
                settings.getOrDefault(Setting.CALLERS, 0),
                new Limits(
                        Stream.ofNullable(settings.get(Setting.TIMEOUT))
                                .mapToInt(Integer::intValue)
                                .findFirst(),
                        Stream.ofNullable(settings.get(Setting.PAYLOAD))
                                .mapToInt(Integer::intValue)
                                .findFirst()),
                operands.rest());
    }
}
