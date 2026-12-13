package emulation;

import module java.base;

import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSet;
import ghidra.program.model.lang.InstructionBlock;
import ghidra.program.model.lang.RegisterValue;

// --- [SERVICES] ------------------------------------------------------------------------

public final class InstructionCache {
    private final Map<Key, InstructionBlock> blocks = new HashMap<>();
    private final AddressSet decoded = new AddressSet();

    private record Key(Address address, RegisterValue context) {}

    // --- [ENTRIES]

    Optional<InstructionBlock> find(Address address, RegisterValue context) {
        return Optional.ofNullable(blocks.get(new Key(address, context)));
    }

    void put(Address address, RegisterValue context, InstructionBlock block) {
        blocks.put(new Key(address, context), block);
        decoded.add(block.getStartAddress(), block.getMaxAddress());
    }

    void written(Address address, int length) {
        Optional.of(address)
                .filter(Address::isMemoryAddress)
                .filter(start -> decoded.intersects(start, start.addWrap(Math.max(length, 1) - 1L)))
                .ifPresent(_ -> {
                    blocks.clear();
                    decoded.clear();
                });
    }
}
