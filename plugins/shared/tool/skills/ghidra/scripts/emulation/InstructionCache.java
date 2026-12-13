package emulation;

import module java.base;

import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSet;
import ghidra.program.model.lang.InstructionBlock;
import ghidra.program.model.lang.RegisterValue;

// --- [SERVICES] ------------------------------------------------------------------------

final class InstructionCache {
    private final Map<Key, InstructionBlock> blocks = new HashMap<>();
    private final AddressSet decoded = new AddressSet();

    private record Key(Address address, RegisterValue context) {}

    // --- [ENTRIES]

    InstructionBlock get(Address address, RegisterValue context) {
        return blocks.get(new Key(address, context));
    }

    void put(Address address, RegisterValue context, InstructionBlock block) {
        blocks.put(new Key(address, context), block);
        decoded.add(block.getStartAddress(), block.getMaxAddress());
    }

    void written(Address address, int length) {
        if (address.isMemoryAddress()
                && decoded.intersects(address, address.addWrap(Math.max(length, 1) - 1L))) {
            blocks.clear();
            decoded.clear();
        }
    }
}
