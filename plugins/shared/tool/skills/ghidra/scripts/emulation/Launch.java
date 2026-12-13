package emulation;

import module java.base;

import callgraph.Seed;

import com.google.common.collect.ImmutableMap;

import ghidra.program.model.address.Address;
import ghidra.program.model.lang.Register;
import ghidra.program.model.listing.Program;
import ghidra.util.NumericUtilities;

import headless.Fault;
import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public record Launch(
        String id, Launch.Machines machines, Launch.Target target, Launch.State state, Launch.Probe probe) {
    public enum Machines {
        FRESH,
        KEPT
    }

    public record Target(Address entry, long steps) {}

    public record State(Map<Register, BigInteger> registers, Map<Address, byte[]> memory) {}

    public record Probe(Map<Address, Integer> reads, List<Register> results) {}

    // --- [PREPARATION]

    public static Result<Launch> prepare(
            Program program, Plan.Run run, long budget, Convention convention) {
        Result<String> id =
                Result.of(
                        Optional.ofNullable(run.id()).filter(Predicate.not(String::isBlank)),
                        () -> new Fault.Refused("id is absent"));
        Result<Address> entry =
                Result.ofNullable(run.entry(), () -> new Fault.Refused("entry is absent"))
                        .flatMap(text -> entry(program, text));
        Result<Long> steps =
                Result.cond(
                        budget > 0,
                        () -> budget,
                        () -> new Fault.Invalid("Steps", budget, "is no positive count"));
        Result<Map<Register, BigInteger>> registers =
                entries(run.registers(), name -> register(program, name), Launch::number);
        Result<Map<Address, byte[]>> memory =
                entries(run.memory(), text -> address(program, text), Launch::bytes);
        Result<Map<Address, Integer>> reads =
                entries(
                        run.reads(),
                        text -> address(program, text),
                        length ->
                                Result.cond(
                                        length != null && length > 0,
                                        () -> length,
                                        () -> new Fault.Invalid("Read length", length, "is no count")));
        Result<List<Register>> results =
                run.results().isEmpty()
                        ? new Result.Success<>(List.of(convention.result()))
                        : Result.all(run.results().stream().map(name -> register(program, name)));
        return Result.zip(
                id,
                entry.zip(steps, Target::new),
                registers.zip(memory, State::new),
                reads.zip(results, Probe::new),
                (name, target, state, probe) ->
                        new Launch(
                                name,
                                run.keep() ? Machines.KEPT : Machines.FRESH,
                                target,
                                state,
                                probe));
    }

    // --- [FIELDS]

    private static <K, V, R> Result<Map<K, V>> entries(
            Map<String, R> raw, Function<String, Result<K>> key, Function<R, Result<V>> value) {
        return Result.all(
                        raw.entrySet().stream()
                                .map(each ->
                                        key.apply(each.getKey())
                                                .zip(value.apply(each.getValue()), Map::entry)))
                .flatMap(pairs ->
                        Result.<Map<K, V>>attempt(
                                () -> ImmutableMap.copyOf(pairs), IllegalArgumentException.class));
    }

    private static Result<Address> address(Program program, String text) {
        return Result.ofNullable(
                program.getAddressFactory().getAddress(text),
                () -> new Fault.Invalid("Address", text, "does not parse"));
    }

    private static Result<Address> entry(Program program, String text) {
        return text.startsWith("0x")
                ? address(program, text)
                : Seed.parse(text)
                        .functions(program)
                        .flatMap(found ->
                                Result.cond(
                                        found.size() == 1,
                                        () -> found.getFirst().getEntryPoint(),
                                        () -> new Fault.Invalid(
                                                "Entry", text, "matches %s functions".formatted(found.size()))));
    }

    private static Result<Register> register(Program program, String name) {
        return Result.ofNullable(
                program.getLanguage().getRegister(name),
                () -> new Fault.Invalid("Register", name, "is absent from the language"));
    }

    private static Result<BigInteger> number(String text) {
        return Result.<BigInteger>attempt(
                        () -> NumericUtilities.decodeBigInteger(text), NumberFormatException.class)
                .mapFaults(_ -> new Fault.Invalid("Value", text, "is no number"));
    }

    private static Result<byte[]> bytes(String text) {
        return Result.<byte[]>attempt(
                        () -> NumericUtilities.convertStringToBytes(text), IllegalArgumentException.class)
                .flatMap(found -> Result.ofNullable(found, () -> new Fault.Refused("no bytes")))
                .mapFaults(_ -> new Fault.Invalid("Bytes", text, "are no hex bytes"));
    }
}
