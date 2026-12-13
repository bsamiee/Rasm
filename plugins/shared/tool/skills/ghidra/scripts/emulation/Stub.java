package emulation;

import module java.base;

import callgraph.Functions;

import com.google.common.collect.Streams;

import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.Reference;

import util.CollectionUtils;

// --- [MODELS] --------------------------------------------------------------------------

public record Stub(Address address, String name, Optional<String> effect, List<Address> slots) {
    private static final long STRIDE = 0x10L;

    private record Pointed(Function external, List<Address> slots) {}

    public static List<Stub> of(Program program, Layout layout, Map<String, String> effects) {
        Stream<Stub> thunks =
                Functions.internal(program)
                        .filter(Function::isThunk)
                        .filter(thunk -> Functions.thunked(thunk).isExternal())
                        .map(thunk -> stub(thunk.getEntryPoint(), thunk, List.of(), effects));
        Stream<Pointed> pointed =
                CollectionUtils.asStream(program.getFunctionManager().getExternalFunctions())
                        .map(external -> new Pointed(external, slots(external)))
                        .filter(external -> !external.slots().isEmpty());
        Stream<Stub> traps =
                Streams.mapWithIndex(
                        pointed,
                        (each, index) ->
                                stub(
                                        layout.traps().add(index * STRIDE),
                                        each.external(),
                                        each.slots(),
                                        effects));
        return Stream.concat(thunks, traps).toList();
    }

    private static Stub stub(
            Address address, Function function, List<Address> slots, Map<String, String> effects) {
        String name = Functions.thunked(function).getName();
        return new Stub(address, name, Optional.ofNullable(effects.get(name)), slots);
    }

    private static List<Address> slots(Function external) {
        Program program = external.getProgram();
        return CollectionUtils.asStream(
                        program.getReferenceManager().getReferencesTo(external.getEntryPoint()))
                .map(Reference::getFromAddress)
                .map(program.getListing()::getDataAt)
                .filter(Objects::nonNull)
                .filter(Data::isPointer)
                .map(Data::getAddress)
                .toList();
    }

    public String row() {
        return Stream.concat(
                        Stream.of(
                                address.toString(),
                                name,
                                effect.isPresent() ? "requested" : "fallback"),
                        slots.stream().map(slot -> "slot=" + slot))
                .collect(Collectors.joining(" "));
    }
}
