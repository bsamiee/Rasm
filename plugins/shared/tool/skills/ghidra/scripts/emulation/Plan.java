package emulation;

import module java.base;

import callgraph.Selection.Seed;

import com.google.common.collect.ImmutableMultiset;
import com.google.common.collect.Streams;
import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import com.google.gson.JsonDeserializer;
import com.google.gson.JsonParseException;
import com.google.gson.reflect.TypeToken;
import com.google.gson.stream.JsonReader;

import ghidra.program.model.address.Address;
import ghidra.program.model.lang.Register;
import ghidra.program.model.listing.Program;
import ghidra.util.NumericUtilities;

import headless.Fault;
import headless.Result;

import org.apache.commons.lang3.StringUtils;

// --- [TYPES] ---------------------------------------------------------------------------

public record Plan(Long steps, Map<String, String> stubs, List<Plan.Run> runs) {

    // --- [CONSTRUCTION]

    private static final long STEPS = 100_000;

    public record Run(
            String id,
            Address entry,
            boolean keep,
            Long steps,
            Map<Register, BigInteger> registers,
            Map<Address, byte[]> memory,
            Map<Address, Integer> reads,
            List<Register> results) {
        public Run {
            registers = Objects.requireNonNullElse(registers, Map.of());
            memory = Objects.requireNonNullElse(memory, Map.of());
            reads = Objects.requireNonNullElse(reads, Map.of());
            results = Objects.requireNonNullElse(results, List.of());
        }

        private Run within(long budget) {
            return new Run(
                    id,
                    entry,
                    keep,
                    Objects.requireNonNullElse(steps, budget),
                    registers,
                    memory,
                    reads,
                    results);
        }
    }

    public Plan {
        steps = Objects.requireNonNullElse(steps, STEPS);
        stubs = Objects.requireNonNullElse(stubs, Map.of());
        runs = Objects.requireNonNullElse(runs, List.of());
    }

    // --- [READING]

    public static Result<Plan> read(Path file, Program program) {
        Gson gson =
                new GsonBuilder()
                        .registerTypeAdapter(Address.class, decoder(text -> address(program, text)))
                        .registerTypeAdapter(
                                Register.class, decoder(text -> register(program, text)))
                        .registerTypeAdapter(BigInteger.class, decoder(Plan::number))
                        .registerTypeAdapter(byte[].class, decoder(Plan::bytes))
                        .create();
        return Result.attempt(() -> decode(gson, file), IOException.class)
                .flatMap(plan -> Result.ofNullable(plan, new Fault.Refused("holds no plan")))
                .mapFaults(fault -> new Fault.Within("Plan", file, fault));
    }

    private static Plan decode(Gson gson, Path file) throws IOException {
        try (var json = new JsonReader(Files.newBufferedReader(file))) {
            return Result.attempt(
                            () -> gson.fromJson(json, TypeToken.get(Plan.class)),
                            JsonParseException.class)
                    .mapFaults(fault -> new Fault.Within("Value", json.getPreviousPath(), fault))
                    .orThrow();
        }
    }

    private static <T> JsonDeserializer<T> decoder(Function<String, Result<T>> parse) {
        return (json, _, _) -> parse.apply(json.getAsString()).orThrow();
    }

    private static Result<Address> address(Program program, String text) {
        return text.startsWith(Seed.ADDRESS.prefix())
                ? Seed.address(program, text)
                : Seed.functions(program, text)
                        .flatMap(found ->
                                Result.cond(
                                        found.size() == 1,
                                        found.getFirst().getEntryPoint(),
                                        new Fault.Invalid(
                                                "Seed", text, "matches several functions")));
    }

    private static Result<Register> register(Program program, String name) {
        return Result.ofNullable(
                program.getLanguage().getRegister(name),
                new Fault.Invalid("Register", name, "is absent from the language"));
    }

    private static Result<BigInteger> number(String text) {
        return Result.attempt(
                () -> NumericUtilities.decodeBigInteger(text), NumberFormatException.class);
    }

    private static Result<byte[]> bytes(String text) {
        return Result.attempt(
                        () -> NumericUtilities.convertStringToBytes(text),
                        IllegalArgumentException.class)
                .flatMap(found ->
                        Result.ofNullable(
                                found, new Fault.Invalid("Bytes", text, "are no hex bytes")));
    }

    // --- [RUNS]

    public Result<List<Run>> check() {
        Stream<Fault> repeated =
                ImmutableMultiset.copyOf(
                                runs.stream()
                                        .filter(Objects::nonNull)
                                        .map(Run::id)
                                        .filter(StringUtils::isNotBlank)
                                        .iterator())
                        .entrySet()
                        .stream()
                        .filter(id -> id.getCount() > 1)
                        .map(id -> new Fault.Invalid("Run", id.getElement(), "repeats its id"));
        Stream<Fault> invalid =
                Streams.mapWithIndex(runs.stream(), this::faults).flatMap(Function.identity());
        return Result.unless(
                Stream.concat(repeated, invalid),
                () -> runs.stream().map(run -> run.within(steps)).toList());
    }

    private Stream<Fault> faults(Run run, long index) {
        String path = "$.runs[%s]".formatted(index);
        return switch (run) {
            case null -> Stream.of(new Fault.Invalid("Run", path, "is null"));
            case Run present ->
                    Stream.of(
                                    Map.entry(StringUtils.isBlank(present.id()), "has no id"),
                                    Map.entry(present.entry() == null, "has no entry"),
                                    Map.entry(
                                            Objects.requireNonNullElse(present.steps(), steps) <= 0,
                                            "takes no positive step count"),
                                    Map.entry(
                                            Stream.of(present.registers(), present.memory())
                                                    .flatMap(values -> values.values().stream())
                                                    .anyMatch(Objects::isNull),
                                            "sets a null value"),
                                    Map.entry(
                                            !present.reads().values().stream()
                                                    .allMatch(
                                                            length -> length != null && length > 0),
                                            "reads no positive length"))
                            .filter(Map.Entry::getKey)
                            .map(check ->
                                    new Fault.Invalid(
                                            "Run",
                                            StringUtils.defaultIfBlank(present.id(), path),
                                            check.getValue()));
        };
    }
}
