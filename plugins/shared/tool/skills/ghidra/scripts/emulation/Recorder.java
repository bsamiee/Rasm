package emulation;

import module java.base;

import com.google.common.collect.Multiset;
import com.google.common.collect.TreeMultiset;

import ghidra.app.plugin.processors.sleigh.SleighLanguage;
import ghidra.pcode.emu.PcodeEmulationCallbacks;
import ghidra.pcode.emu.PcodeThread;
import ghidra.pcode.exec.PcodeArithmetic.Purpose;
import ghidra.pcode.exec.PcodeExecutorStatePiece;
import ghidra.pcode.exec.PcodeExecutorStatePiece.Reason;
import ghidra.pcode.exec.PcodeExpression;
import ghidra.pcode.exec.PcodeFrame;
import ghidra.pcode.exec.PcodeProgram;
import ghidra.pcode.exec.PcodeStateCallbacks;
import ghidra.pcode.exec.PcodeUseropLibrary;
import ghidra.pcode.exec.SleighProgramCompiler;
import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSet;
import ghidra.program.model.address.AddressSetView;
import ghidra.program.model.address.AddressSpace;
import ghidra.program.model.listing.Instruction;
import ghidra.program.model.listing.Program;
import ghidra.program.model.mem.Memory;
import ghidra.program.model.mem.MemoryAccessException;
import ghidra.program.model.pcode.PcodeOp;

// --- [SERVICES] ------------------------------------------------------------------------

public final class Recorder implements PcodeEmulationCallbacks<byte[]> {
    private final Memory memory;
    private final AddressSetView loaded;
    private final Map<Address, Stub> stubs;
    private final PcodeExpression target;
    private final InstructionCache cache;
    private final List<String> calls = new ArrayList<>();
    private final AddressSet executed = new AddressSet();
    private final AddressSet uninitialized = new AddressSet();
    private final Multiset<String> userops = TreeMultiset.create();
    private long budget;
    private long steps;

    Recorder(
            Program program,
            Map<Address, Stub> stubs,
            Convention convention,
            InstructionCache cache) {
        this.memory = program.getMemory();
        this.loaded = memory.getLoadedAndInitializedAddressSet();
        this.stubs = stubs;
        this.target =
                SleighProgramCompiler.compileExpression(
                        (SleighLanguage) program.getLanguage(), convention.target());
        this.cache = cache;
    }

    // --- [RUNS]

    void begin(long limit) {
        budget = limit;
        steps = 0;
        calls.clear();
        executed.clear();
        uninitialized.clear();
        userops.clear();
    }

    long steps() {
        return steps;
    }

    List<String> calls() {
        return List.copyOf(calls);
    }

    AddressSetView executed() {
        return new AddressSet(executed);
    }

    AddressSetView uninitialized() {
        return new AddressSet(uninitialized);
    }

    Map<String, Integer> userops() {
        return userops.entrySet().stream()
                .collect(
                        Collectors.toMap(
                                Multiset.Entry::getElement,
                                Multiset.Entry::getCount,
                                Integer::sum,
                                LinkedHashMap::new));
    }

    private void step(PcodeThread<byte[]> thread) {
        steps++;
        thread.setSuspended(steps >= budget);
    }

    // --- [CALLBACKS]

    @Override
    public <A, U> AddressSetView readUninitialized(
            PcodeThread<byte[]> thread,
            PcodeExecutorStatePiece<A, U> piece,
            AddressSetView set,
            Reason reason) {
        return set.isEmpty() || !set.getMinAddress().getAddressSpace().isMemorySpace()
                ? set
                : fill(piece, set, reason);
    }

    private <A, U> AddressSetView fill(
            PcodeExecutorStatePiece<A, U> piece, AddressSetView set, Reason reason) {
        AddressSetView image = set.intersect(loaded);
        PcodeExecutorStatePiece<A, byte[]> bytes =
                PcodeStateCallbacks.checkValueDomain(piece, byte[].class);
        image.forEach(range -> {
            byte[] buffer = new byte[(int) range.getLength()];
            try {
                memory.getBytes(range.getMinAddress(), buffer);
            } catch (MemoryAccessException exception) {
                throw new IllegalStateException(exception);
            }
            bytes.setVarInternal(
                    range.getAddressSpace(),
                    range.getMinAddress().getOffset(),
                    buffer.length,
                    buffer);
        });
        AddressSetView missing = image.isEmpty() ? set : set.subtract(image);
        Optional.of(reason)
                .filter(Reason.EXECUTE_READ::equals)
                .ifPresent(_ -> uninitialized.add(missing));
        return missing;
    }

    @Override
    public <A, U> void dataWritten(
            PcodeThread<byte[]> thread,
            PcodeExecutorStatePiece<A, U> piece,
            AddressSpace space,
            A offset,
            int length,
            U value) {
        if (space.isMemorySpace()) {
            delegateDataWritten(thread, piece, space, offset, length, value);
        }
    }

    @Override
    public <A, U> void dataWritten(
            PcodeThread<byte[]> thread,
            PcodeExecutorStatePiece<A, U> piece,
            Address address,
            int length,
            U value) {
        cache.written(address, length);
    }

    @Override
    public void beforeExecuteInject(
            PcodeThread<byte[]> thread, Address address, PcodeProgram program) {
        Optional.ofNullable(stubs.get(address))
                .ifPresent(stub ->
                        calls.add(
                                "%s %s from %s"
                                        .formatted(
                                                steps,
                                                stub.name(),
                                                thread.getArithmetic()
                                                        .toAddress(
                                                                target.evaluate(
                                                                        thread.getExecutor()),
                                                                address.getAddressSpace(),
                                                                Purpose.INSPECT))));
    }

    @Override
    public void afterExecuteInject(PcodeThread<byte[]> thread, Address address) {
        step(thread);
    }

    @Override
    public void afterExecuteInstruction(PcodeThread<byte[]> thread, Instruction instruction) {
        executed.add(instruction.getMinAddress(), instruction.getMaxAddress());
        step(thread);
    }

    @Override
    public boolean handleMissingUserop(
            PcodeThread<byte[]> thread,
            PcodeOp op,
            PcodeFrame frame,
            String opName,
            PcodeUseropLibrary<byte[]> library) {
        userops.add(opName);
        return true;
    }
}
