package emulation;

import module java.base;

import com.google.gson.Gson;
import com.google.gson.JsonParseException;

import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public record Plan(Long steps, Map<String, String> stubs, List<Plan.Run> runs) {
    public static final long STEPS = 100_000;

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
        try {
            return switch (new Gson().fromJson(Files.readString(file), Plan.class)) {
                case null -> new Result.Failure<>("Plan `%s` is empty".formatted(file));
                case Plan plan when plan.budget() < 1 ->
                        new Result.Failure<>("Plan `%s` sets no positive steps".formatted(file));
                case Plan plan -> new Result.Success<>(plan);
            };
        } catch (IOException | JsonParseException exception) {
            return new Result.Failure<>(
                    "Plan `%s` is unreadable, %s".formatted(file, Result.cause(exception)));
        }
    }

    // --- [BUDGETS]

    public long budget() {
        return Objects.requireNonNullElse(steps, STEPS);
    }

    public long budget(Run run) {
        return Objects.requireNonNullElse(run.steps(), budget());
    }
}
