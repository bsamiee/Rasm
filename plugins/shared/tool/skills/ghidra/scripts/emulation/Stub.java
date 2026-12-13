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

public record Stub(Address address, String name, List<Address> slots) {
    private static final long STRIDE = 0x10L;

    private record Pointed(Function external, List<Address> slots) {}

    // --- [DISCOVERY]

    public static List<Stub> of(Program program, Layout layout) {
        Stream<Stub> thunks =
                Functions.internal(program)
                        .filter(Function::isThunk)
                        .flatMap(thunk ->
                                switch (Functions.thunked(thunk)) {
                                    case Function external when external.isExternal() ->
                                            Stream.of(new Stub(thunk.getEntryPoint(), external.getName(), List.of()));
                                    case Function _ -> Stream.<Stub>empty();
                                });
        Stream<Pointed> pointed =
                CollectionUtils.asStream(program.getFunctionManager().getExternalFunctions())
                        .map(external ->
                                new Pointed(
                                        external,
                                        CollectionUtils.asStream(
                                                        program.getReferenceManager()
                                                                .getReferencesTo(external.getEntryPoint()))
                                                .map(Reference::getFromAddress)
                                                .map(program.getListing()::getDataAt)
                                                .filter(Objects::nonNull)
                                                .filter(Data::isPointer)
                                                .map(Data::getAddress)
                                                .toList()))
                        .filter(external -> !external.slots().isEmpty());
        return Stream.concat(
                        thunks,
                        Streams.mapWithIndex(
                                pointed,
                                (external, index) ->
                                        new Stub(
                                                layout.traps().add(index * STRIDE),
                                                external.external().getName(),
                                                external.slots())))
                .toList();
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
