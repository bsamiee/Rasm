package emulation;

import module java.base;

import com.google.gson.Gson;
import com.google.gson.JsonParseException;

import headless.Fault;
import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public record Plan(Long steps, Map<String, String> stubs, List<Plan.Run> runs) {
    private static final long STEPS = 100_000;

    public Plan {
        stubs = Objects.requireNonNullElse(stubs, Map.of());
        runs = Objects.requireNonNullElse(runs, List.of());
    }

    public record Run(
            String id,
            String entry,
            boolean keep,
            Long steps,
            Map<String, String> registers,
            Map<String, String> memory,
            Map<String, Integer> reads,
            List<String> results) {
        public Run {
            registers = Objects.requireNonNullElse(registers, Map.of());
            memory = Objects.requireNonNullElse(memory, Map.of());
            reads = Objects.requireNonNullElse(reads, Map.of());
            results = Objects.requireNonNullElse(results, List.of());
        }
    }

    // --- [READING]

    public static Result<Plan> read(Path file) {
        return Result.<Plan>attempt(
                        () -> new Gson().fromJson(Files.readString(file), Plan.class),
                        IOException.class,
                        JsonParseException.class)
                .flatMap(plan -> Result.ofNullable(plan, () -> new Fault.Refused("holds no plan")))
                .mapFaults(fault -> new Fault.Within("Plan", file, fault));
    }

    // --- [BUDGETS]

    public long budget(Run run) {
        return Objects.requireNonNullElse(run.steps(), Objects.requireNonNullElse(steps, STEPS));
    }
}
