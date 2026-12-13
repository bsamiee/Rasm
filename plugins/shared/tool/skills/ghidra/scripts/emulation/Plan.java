package emulation;

import module java.base;

import callgraph.Selection.Seed;

import com.google.gson.Gson;
import com.google.gson.GsonBuilder;
import com.google.gson.JsonDeserializer;
import com.google.gson.JsonParseException;

import ghidra.program.model.address.Address;
import ghidra.program.model.lang.Register;
import ghidra.program.model.listing.Program;
import ghidra.util.NumericUtilities;

import headless.Fault;
import headless.Result;
import headless.Script;

import org.apache.commons.lang3.StringUtils;

// --- [MODELS] --------------------------------------------------------------------------

public record Plan(Long steps, Map<String, String> stubs, List<Plan.Run> runs) {
    private static final long STEPS = 100_000;

    public Plan {
        steps = Objects.requireNonNullElse(steps, STEPS);
        stubs = Objects.requireNonNullElse(stubs, Map.of());
        runs = Objects.requireNonNullElse(runs, List.of());
    }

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
    }

    public long budget(Run run) {
        return Objects.requireNonNullElse(run.steps(), steps);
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
        return Result.attempt(
                        () -> gson.fromJson(Files.readString(file), Plan.class),
                        IOException.class,
                        JsonParseException.class)
                .flatMap(plan -> Result.ofNullable(plan, new Fault.Refused("holds no plan")))
                .mapFaults(fault -> new Fault.Within("Plan", file, fault));
    }

    private static <T> JsonDeserializer<T> decoder(Function<String, Result<T>> parse) {
        return (json, _, _) ->
                switch (parse.apply(json.getAsString())) {
                    case Result.Success(var value) -> value;
                    case Result.Failure(var faults) ->
                            throw new JsonParseException(faults.getFirst().text());
                };
    }

    private static Result<Address> address(Program program, String text) {
        return text.startsWith(Seed.ADDRESS.prefix())
                ? Script.address(program, text)
                : Seed.functions(program, text)
                        .flatMap(found ->
                                Result.cond(
                                        found.size() == 1,
                                        () -> found.getFirst().getEntryPoint(),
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

    // --- [CHECKS]

    public Result<Plan> check(Set<String> externals) {
        Stream<Result<String>> named =
                stubs.keySet().stream()
                        .map(name ->
                                require(
                                        externals.contains(name),
                                        "Stub",
                                        name,
                                        "names no external function"));
        return Result.all(Stream.concat(named, runs.stream().flatMap(this::checks)))
                .flatMap(_ -> Result.keyed("Id", runs.stream(), Run::id, Run::entry))
                .map(_ -> this);
    }

    private Stream<Result<String>> checks(Run run) {
        boolean counted =
                run.reads().values().stream().allMatch(length -> length != null && length > 0);
        return Stream.of(
                require(StringUtils.isNotBlank(run.id()), "Run", run.id(), "has no id"),
                require(run.entry() != null, "Run", run.id(), "has no entry"),
                require(budget(run) > 0, "Run", run.id(), "takes no positive step count"),
                require(counted, "Run", run.id(), "reads no positive length"));
    }

    private static Result<String> require(boolean test, String noun, String name, String reason) {
        return Result.cond(test, () -> reason, new Fault.Invalid(noun, name, reason));
    }
}
