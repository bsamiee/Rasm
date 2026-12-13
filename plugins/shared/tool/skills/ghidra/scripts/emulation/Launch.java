package emulation;

import module java.base;

import callgraph.Seed;

import ghidra.program.model.address.Address;
import ghidra.program.model.lang.Register;
import ghidra.program.model.listing.Program;
import ghidra.util.NumericUtilities;

import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public record Launch(
        String id, boolean keep, Launch.Target target, Launch.State state, Launch.Probe probe) {
    public record Target(Address entry, long steps) {}

    public record State(Map<Register, BigInteger> registers, Map<Address, byte[]> memory) {}

    public record Probe(Map<Address, Integer> reads, List<Register> results) {}

    // --- [PREPARATION]

    public static Result<Launch> prepare(
            Program program,
            Plan plan,
            Plan.Run run,
            long index,
            Set<String> repeated,
            Convention convention) {
        Result<String> id =
                Optional.ofNullable(run.id())
                        .filter(Predicate.not(String::isBlank))
                        .<Result<String>>map(name ->
                                repeated.contains(name)
                                        ? new Result.Failure<>(
                                                "Id `%s` repeats in another run".formatted(name))
                                        : new Result.Success<>(name))
                        .orElseGet(() -> new Result.Failure<>("Id is absent"));
        Result<Address> entry =
                Optional.ofNullable(run.entry())
                        .map(text -> entry(program, text))
                        .orElseGet(() -> new Result.Failure<>("Entry is absent"));
        long budget = plan.budget(run);
        Result<Long> steps =
                budget > 0
                        ? new Result.Success<>(budget)
                        : new Result.Failure<>("Steps `%s` is no positive count".formatted(budget));
        Result<Map<Register, BigInteger>> registers =
                entries(run.registers(), name -> register(program, name), Launch::number);
        Result<Map<Address, byte[]>> memory =
                entries(run.memory(), text -> address(program, text), Launch::bytes);
        Result<Map<Address, Integer>> reads =
                entries(
                        run.reads(),
                        text -> address(program, text),
                        length ->
                                length != null && length > 0
                                        ? new Result.Success<>(length)
                                        : new Result.Failure<>(
                                                "Read length `%s` is no count".formatted(length)));
        Result<List<Register>> results =
                run.results().isEmpty()
                        ? new Result.Success<>(List.of(convention.result()))
                        : Result.all(run.results().stream().map(name -> register(program, name)));
        return id.map(name ->
                        (Function<Target, Function<State, Function<Probe, Launch>>>)
                                target ->
                                        state ->
                                                probe ->
                                                        new Launch(
                                                                name,
                                                                run.keep(),
                                                                target,
                                                                state,
                                                                probe))
                .zip(entry.zip(steps, Target::new), Function::apply)
                .zip(registers.zip(memory, State::new), Function::apply)
                .zip(reads.zip(results, Probe::new), Function::apply)
                .mapFailure(cause ->
                        cause.lines()
                                .map(line -> "Run %s: %s".formatted(index, line))
                                .collect(Collectors.joining("\n")));
    }

    // --- [FIELDS]

    private static <K, V, R> Result<Map<K, V>> entries(
            Map<String, R> raw, Function<String, Result<K>> key, Function<R, Result<V>> value) {
        return Result.all(
                        raw.entrySet().stream()
                                .map(each ->
                                        key.apply(each.getKey())
                                                .zip(value.apply(each.getValue()), Map::entry)))
                .map(pairs ->
                        pairs.stream()
                                .collect(
                                        Collectors.toUnmodifiableMap(
                                                Map.Entry::getKey,
                                                Map.Entry::getValue,
                                                (first, _) -> first)));
    }

    private static Result<Address> address(Program program, String text) {
        return switch (program.getAddressFactory().getAddress(text)) {
            case null -> new Result.Failure<>("`%s` names no address".formatted(text));
            case Address found -> new Result.Success<>(found);
        };
    }

    private static Result<Address> entry(Program program, String text) {
        return text.startsWith("0x")
                ? address(program, text)
                : Seed.functions(text, program)
                        .flatMap(found ->
                                found.size() == 1
                                        ? new Result.Success<>(found.getFirst().getEntryPoint())
                                        : new Result.Failure<>(
                                                "Entry `%s` matches %s functions"
                                                        .formatted(text, found.size())));
    }

    private static Result<Register> register(Program program, String name) {
        return switch (program.getLanguage().getRegister(name)) {
            case null -> new Result.Failure<>("`%s` names no register".formatted(name));
            case Register found -> new Result.Success<>(found);
        };
    }

    private static Result<BigInteger> number(String text) {
        try {
            return new Result.Success<>(NumericUtilities.decodeBigInteger(text));
        } catch (NumberFormatException _) {
            return new Result.Failure<>("`%s` is no number".formatted(text));
        }
    }

    private static Result<byte[]> bytes(String text) {
        try {
            return switch (NumericUtilities.convertStringToBytes(text)) {
                case null -> new Result.Failure<>("`%s` is no hex bytes".formatted(text));
                case byte[] found -> new Result.Success<>(found);
            };
        } catch (IllegalArgumentException _) {
            return new Result.Failure<>("`%s` is no hex bytes".formatted(text));
        }
    }
}
