package emulation;

import module java.base;

import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressOverflowException;
import ghidra.program.model.address.AddressSpace;
import ghidra.program.model.listing.Program;
import ghidra.program.model.mem.MemoryBlock;

import headless.Fault;
import headless.Result;

// --- [TYPES] ---------------------------------------------------------------------------

public record Layout(Address sentinel, Address traps, Address top) {

    // --- [CONSTRUCTION]

    private static final long REGION = 0x100_0000L;
    private static final long TRAPS = 0x1000L;

    public static Result<Layout> of(Program program) {
        AddressSpace space = program.getAddressFactory().getDefaultAddressSpace();
        Address end =
                Arrays.stream(program.getMemory().getBlocks())
                        .map(MemoryBlock::getEnd)
                        .filter(address -> address.getAddressSpace().equals(space))
                        .max(Comparator.naturalOrder())
                        .orElseGet(space::getMinAddress);
        long gap = REGION - Long.remainderUnsigned(end.getOffset(), REGION);
        return Result.attempt(
                        () -> {
                            Address base = end.addNoWrap(gap);
                            return new Layout(base, base.addNoWrap(TRAPS), base.addNoWrap(REGION));
                        },
                        AddressOverflowException.class)
                .mapFaults(_ ->
                        new Fault.Invalid(
                                "Program",
                                program.getName(),
                                "leaves no region above its last block for the sentinel, traps, and"
                                        + " stack"));
    }

    // --- [ROWS]

    public List<String> rows() {
        return List.of("sentinel " + sentinel, "traps " + traps, "stack " + top);
    }
}
