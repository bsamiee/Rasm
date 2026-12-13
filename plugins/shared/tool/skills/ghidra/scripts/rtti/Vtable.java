package rtti;

import module java.base;

import com.google.common.collect.Streams;

import ghidra.program.model.address.Address;

// --- [MODELS] --------------------------------------------------------------------------

public record Vtable(Address address, TypeInfo type, long offset, List<String> slots) {

    public String row() {
        return "%s %s %s offset=%s slots=%s"
                .formatted(address, type.address(), type.name(), offset, slots.size());
    }

    public Stream<String> rows() {
        return Streams.mapWithIndex(
                slots.stream(), (slot, index) -> "%s %s %s".formatted(address, index, slot));
    }
}
