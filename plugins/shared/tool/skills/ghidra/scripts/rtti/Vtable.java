package rtti;

import module java.base;

import ghidra.program.model.address.Address;

// --- [MODELS] --------------------------------------------------------------------------

public record Vtable(Address address, TypeInfo type, long offset, List<String> slots) {

    public String row() {
        return "%s %s %s offset=%s slots=%s"
                .formatted(address, type.address(), type.name(), offset, slots.size());
    }

    public Stream<String> slotRows() {
        return IntStream.range(0, slots.size())
                .mapToObj(index -> "%s %s %s".formatted(address, index, slots.get(index)));
    }
}
