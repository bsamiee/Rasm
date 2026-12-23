package emulation;

import module java.base;

import com.google.common.collect.ImmutableMultiset;
import com.google.common.collect.Maps;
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
import ghidra.program.model.lang.InstructionBlock;
import ghidra.program.model.lang.RegisterValue;
import ghidra.program.model.listing.Instruction;
import ghidra.program.model.listing.Program;
import ghidra.program.model.mem.Memory;
import ghidra.program.model.pcode.PcodeOp;

import headless.Script;

import org.apache.commons.lang3.function.Failable;

// --- [TYPES] ---------------------------------------------------------------------------

public final class Recorder implements PcodeEmulationCallbacks<byte[]> {

    // --- [FIELDS]

    static final ScopedValue<Run> RUN = ScopedValue.newInstance();

    private final Memory memory;
    private final AddressSetView loaded;
    private final Map<Address, Stub> stubs;
    private final PcodeExpression target;
    private final InstructionCache cache;

    // --- [ACTIVITY]

    public record Call(long step, String stub, Address from) {}

    public record Activity(
            long steps,
            List<Call> calls,
            AddressSetView executed,
            AddressSetView uninitialized,
            Multiset<String> userops) {}

    static final class Run {
        private final long budget;
        private final List<Call> calls = new ArrayList<>();
        private final AddressSet executed = new AddressSet();
        private final AddressSet uninitialized = new AddressSet();
        private final Multiset<String> userops = TreeMultiset.create();
        private long steps;

        Run(long budget) {
            this.budget = budget;
        }

        Activity activity() {
            return new Activity(
                    steps,
                    List.copyOf(calls),
                    new AddressSet(executed),
                    new AddressSet(uninitialized),
                    ImmutableMultiset.copyOf(userops));
        }
    }

    // --- [INSTRUCTION_CACHE]

    static final class InstructionCache {
        private final Map<Key, InstructionBlock> blocks = Maps.newHashMap();
        private final AddressSet decoded = new AddressSet();

        private record Key(Address address, RegisterValue context) {}

        InstructionBlock get(Address address, RegisterValue context) {
            return blocks.get(new Key(address, context));
        }

        void put(Address address, RegisterValue context, InstructionBlock block) {
            blocks.put(new Key(address, context), block);
            decoded.add(block.getStartAddress(), block.getMaxAddress());
        }

        private void written(Address address, int length) {
            if (address.isMemoryAddress()
                    && decoded.intersects(address, address.addWrap(Math.max(length, 1) - 1L))) {
                blocks.clear();
                decoded.clear();
            }
        }
    }

    // --- [CONSTRUCTION]

    Recorder(
            Program program,
            Map<Address, Stub> stubs,
            Convention convention,
            InstructionCache cache) {
        this.memory = program.getMemory();
        this.loaded = memory.getLoadedAndInitializedAddressSet();
        this.stubs = stubs;
        this.cache = cache;
        this.target =
                SleighProgramCompiler.compileExpression(
                        (SleighLanguage) program.getLanguage(), convention.target());
    }

    // --- [MEMORY]

    @Override
    public <A, U> AddressSetView readUninitialized(
            PcodeThread<byte[]> thread,
            PcodeExecutorStatePiece<A, U> piece,
            AddressSetView set,
            Reason reason) {
        return set.isEmpty() || !set.getMinAddress().getAddressSpace().isMemorySpace()
                ? set
                : load(PcodeStateCallbacks.checkValueDomain(piece, byte[].class), set, reason);
    }

    private <A> AddressSetView load(
            PcodeExecutorStatePiece<A, byte[]> piece, AddressSetView set, Reason reason) {
        AddressSetView image = set.intersect(loaded);
        image.forEach(range -> {
            byte[] buffer = new byte[(int) range.getLength()];
            Failable.run(() -> memory.getBytes(range.getMinAddress(), buffer));
            piece.setVarInternal(
                    range.getAddressSpace(),
                    range.getMinAddress().getOffset(),
                    buffer.length,
                    buffer);
        });
        AddressSetView missing = set.subtract(image);
        if (reason == Reason.EXECUTE_READ) {
            RUN.get().uninitialized.add(missing);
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

    // --- [EXECUTION]

    @Override
    public void beforeExecuteInject(
            PcodeThread<byte[]> thread, Address address, PcodeProgram program) {
        Stub stub = stubs.get(address);
        if (stub != null) {
            Address from =
                    thread.getArithmetic()
                            .toAddress(
                                    target.evaluate(thread.getExecutor()),
                                    address.getAddressSpace(),
                                    Purpose.INSPECT);
            Run run = RUN.get();
            run.calls.add(new Call(run.steps, stub.name(), from));
        }
    }

    @Override
    public void afterExecuteInject(PcodeThread<byte[]> thread, Address address) {
        step(thread);
    }

    @Override
    public void afterExecuteInstruction(PcodeThread<byte[]> thread, Instruction instruction) {
        RUN.get().executed.add(instruction.getMinAddress(), instruction.getMaxAddress());
        step(thread);
    }

    private static void step(PcodeThread<byte[]> thread) {
        Run run = RUN.get();
        run.steps++;
        thread.setSuspended(run.steps >= run.budget || Script.MONITOR.get().isCancelled());
    }

    // --- [USEROPS]

    @Override
    public boolean handleMissingUserop(
            PcodeThread<byte[]> thread,
            PcodeOp op,
            PcodeFrame frame,
            String opName,
            PcodeUseropLibrary<byte[]> library) {
        RUN.get().userops.add(opName);
        return true;
    }
}
