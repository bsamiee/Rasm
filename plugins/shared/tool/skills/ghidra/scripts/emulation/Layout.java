package emulation;

import module java.base;

import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSpace;
import ghidra.program.model.listing.Program;
import ghidra.program.model.mem.MemoryBlock;

// --- [MODELS] --------------------------------------------------------------------------

public record Layout(Address sentinel, Address traps, Address top) {
    private static final long REGION = 0x100_0000L;
    private static final long TRAPS = 0x1000L;

    public static Layout of(Program program) {
        AddressSpace space = program.getAddressFactory().getDefaultAddressSpace();
        long base =
                (Arrays.stream(program.getMemory().getBlocks())
                                                .map(MemoryBlock::getEnd)
                                                .filter(address ->
                                                        address.getAddressSpace().equals(space))
                                                .mapToLong(Address::getOffset)
                                                .max()
                                                .orElse(0)
                                        / REGION
                                + 1)
                        * REGION;
        return new Layout(
                space.getAddress(base),
                space.getAddress(base + TRAPS),
                space.getAddress(base + REGION));
    }

    // --- [ROWS]

    public List<String> rows() {
        return List.of("sentinel " + sentinel, "traps " + traps, "stack " + top);
    }
}
