package emulation;

import module java.base;

import callgraph.Functions;

import com.google.common.collect.Streams;

import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.Reference;

import util.CollectionUtils;

// --- [MODELS] --------------------------------------------------------------------------

public record Stub(Address address, String name, List<Address> slots) {
    private static final long STRIDE = 0x10L;

    // --- [DISCOVERY]

    public static List<Stub> of(Program program, Layout layout) {
        Stream<Stub> thunks =
                Functions.internal(program)
                        .filter(function -> Functions.thunked(function).isExternal())
                        .map(thunk ->
                                new Stub(
                                        thunk.getEntryPoint(),
                                        Functions.thunked(thunk).getName(),
                                        List.of()));
        Stream<Stub> pointed =
                Streams.mapWithIndex(
                        CollectionUtils.asStream(
                                        program.getFunctionManager().getExternalFunctions())
                                .map(external ->
                                        new Stub(
                                                layout.traps(),
                                                external.getName(),
                                                CollectionUtils.asStream(
                                                                program.getReferenceManager()
                                                                        .getReferencesTo(
                                                                                external
                                                                                        .getEntryPoint()))
                                                        .map(Reference::getFromAddress)
                                                        .map(program.getListing()::getDataAt)
                                                        .filter(Objects::nonNull)
                                                        .filter(Data::isPointer)
                                                        .map(Data::getAddress)
                                                        .toList()))
                                .filter(stub -> !stub.slots().isEmpty()),
                        (stub, index) ->
                                new Stub(
                                        stub.address().add(index * STRIDE),
                                        stub.name(),
                                        stub.slots()));
        return Stream.concat(thunks, pointed).toList();
    }

    // --- [ROWS]

    public String row(Map<String, String> effects) {
        return Stream.concat(
                        Stream.of(
                                address.toString(),
                                name,
                                effects.containsKey(name) ? "requested" : "fallback"),
                        slots.stream().map(slot -> "slot=" + slot))
                .collect(Collectors.joining(" "));
    }
}
