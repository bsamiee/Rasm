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
    public record Call(long step, String stub, Address from) {}

    public record Run(
            long budget,
            List<Call> calls,
            AddressSet executed,
            AddressSet uninitialized,
            Multiset<String> userops) {
        Run(long budget) {
            this(budget, new ArrayList<>(), new AddressSet(), new AddressSet(), TreeMultiset.create());
        }
    }

    private final Memory memory;
    private final AddressSetView loaded;
    private final Map<Address, Stub> stubs;
    private final PcodeExpression target;
    private final InstructionCache cache = new InstructionCache();
    private Run run = new Run(0);
    private long steps;

    Recorder(Program program, Map<Address, Stub> stubs, Convention convention) {
        this.memory = program.getMemory();
        this.loaded = memory.getLoadedAndInitializedAddressSet();
        this.stubs = stubs;
        this.target =
                SleighProgramCompiler.compileExpression(
                        (SleighLanguage) program.getLanguage(), convention.target());
    }

    // --- [RUNS]

    InstructionCache cache() {
        return cache;
    }

    void begin(long budget) {
        run = new Run(budget);
        steps = 0;
    }

    Run run() {
        return run;
    }

    long steps() {
        return steps;
    }

    private void step(PcodeThread<byte[]> thread) {
        steps++;
        thread.setSuspended(steps >= run.budget());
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
                    range.getAddressSpace(), range.getMinAddress().getOffset(), buffer.length, buffer);
        });
        AddressSetView missing = image.isEmpty() ? set : set.subtract(image);
        if (reason == Reason.EXECUTE_READ) {
            run.uninitialized().add(missing);
        }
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
        if (stubs.get(address) instanceof Stub stub) {
            run.calls()
                    .add(new Call(
                            steps,
                            stub.name(),
                            thread.getArithmetic()
                                    .toAddress(
                                            target.evaluate(thread.getExecutor()),
                                            address.getAddressSpace(),
                                            Purpose.INSPECT)));
        }
    }

    @Override
    public void afterExecuteInject(PcodeThread<byte[]> thread, Address address) {
        step(thread);
    }

    @Override
    public void afterExecuteInstruction(PcodeThread<byte[]> thread, Instruction instruction) {
        run.executed().add(instruction.getMinAddress(), instruction.getMaxAddress());
        step(thread);
    }

    @Override
    public boolean handleMissingUserop(
            PcodeThread<byte[]> thread,
            PcodeOp op,
            PcodeFrame frame,
            String opName,
            PcodeUseropLibrary<byte[]> library) {
        run.userops().add(opName);
        return true;
    }
}
