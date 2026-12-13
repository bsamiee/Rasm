package emulation;

import module java.base;

import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressOutOfBoundsException;
import ghidra.program.model.address.AddressSpace;
import ghidra.program.model.listing.Program;
import ghidra.program.model.mem.MemoryBlock;

import headless.Fault;
import headless.Result;

// --- [MODELS] --------------------------------------------------------------------------

public record Layout(Address sentinel, Address traps, Address top) {
    private static final long REGION = 0x100_0000L;
    private static final long TRAPS = 0x1000L;

    public static Result<Layout> of(Program program) {
        AddressSpace space = program.getAddressFactory().getDefaultAddressSpace();
        long end =
                Arrays.stream(program.getMemory().getBlocks())
                        .map(MemoryBlock::getEnd)
                        .filter(address -> address.getAddressSpace().equals(space))
                        .mapToLong(Address::getOffset)
                        .max()
                        .orElse(0);
        long base = Math.floorDiv(end, REGION) * REGION + REGION;
        return Result.attempt(
                        () -> new Layout(
                                space.getAddress(base),
                                space.getAddress(base + TRAPS),
                                space.getAddress(base + REGION)),
                        AddressOutOfBoundsException.class)
                .mapFaults(_ ->
                        new Fault.Invalid(
                                "Program",
                                program.getName(),
                                "leaves no region above its last block for the sentinel, traps, and stack"));
    }

    // --- [ROWS]

    public List<String> rows() {
        return List.of("sentinel " + sentinel, "traps " + traps, "stack " + top);
    }
}
