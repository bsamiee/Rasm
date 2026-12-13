package emulation;

import module java.base;

import com.google.common.collect.ImmutableMap;
import com.google.common.collect.Maps;

import ghidra.pcode.emu.BytesPcodeThread;
import ghidra.pcode.emu.EmulatorUtilities;
import ghidra.pcode.emu.PcodeEmulator;
import ghidra.pcode.emu.PcodeThread;
import ghidra.pcode.emu.SleighInstructionDecoder;
import ghidra.pcode.exec.InterruptPcodeExecutionException;
import ghidra.pcode.exec.PcodeExecutionException;
import ghidra.pcode.exec.PcodeExecutorState;
import ghidra.pcode.exec.SuspendedPcodeExecutionException;
import ghidra.program.model.address.Address;
import ghidra.program.model.lang.InstructionBlock;
import ghidra.program.model.lang.Language;
import ghidra.program.model.lang.Register;
import ghidra.program.model.lang.RegisterValue;
import ghidra.program.model.listing.Program;

import headless.Fault;

// --- [SERVICES] ------------------------------------------------------------------------

public final class Machine extends PcodeEmulator {
    private final Program program;
    private final Layout layout;
    private final Convention convention;
    private final Recorder.InstructionCache cache;
    private final Recorder recorder;

    public Machine(Program program, Layout layout, Convention convention, List<Stub> stubs) {
        var cache = new Recorder.InstructionCache();
        var recorder =
                new Recorder(program, Maps.uniqueIndex(stubs, Stub::address), convention, cache);
        this.program = program;
        this.layout = layout;
        this.convention = convention;
        this.cache = cache;
        this.recorder = recorder;
        super(program.getLanguage(), recorder);
        int pointer = program.getDefaultPointerSize();
        stubs.forEach(stub -> {
            inject(stub.address(), convention.stub(stub.effect()));
            BigInteger target = stub.address().getOffsetAsBigInteger();
            stub.slots().forEach(slot -> getSharedState().setBigInteger(slot, pointer, target));
        });
        addBreakpoint(layout.sentinel(), "1:1");
    }

    // --- [DECODING]

    @Override
    protected BytesPcodeThread createThread(String name) {
        return new BytesPcodeThread(name, this) {
            @Override
            protected SleighInstructionDecoder createInstructionDecoder(
                    PcodeExecutorState<byte[]> sharedState) {
                return new CachingDecoder(Machine.this.getLanguage(), sharedState, cache);
            }
        };
    }

    private static final class CachingDecoder extends SleighInstructionDecoder {
        private final Recorder.InstructionCache cache;

        CachingDecoder(
                Language language, PcodeExecutorState<?> state, Recorder.InstructionCache cache) {
            super(language, state);
            this.cache = cache;
        }

        @Override
        protected boolean useCachedInstruction(Address address, RegisterValue context) {
            if (!super.useCachedInstruction(address, context)
                    && cache.get(address, context) instanceof InstructionBlock found) {
                block = found;
            }
            return super.useCachedInstruction(address, context);
        }

        @Override
        protected void parseNewBlock(Address address, RegisterValue context) {
            super.parseNewBlock(address, context);
            cache.put(address, context, block);
        }
    }

    // --- [RUNS]

    public Trace run(Plan.Run run, long budget) {
        PcodeThread<byte[]> thread = newThread(run.id());
        EmulatorUtilities.initializeRegisters(thread, program, run.entry());
        thread.getExecutor().executeSleigh(convention.enter(layout));
        run.registers()
                .forEach((register, value) ->
                        thread.getState().setRegisterValue(new RegisterValue(register, value)));
        run.memory().forEach(getSharedState()::setConcrete);
        recorder.begin(budget);
        Trace.Stop stop = execute(thread);
        List<Register> inspected =
                run.results().isEmpty() ? List.of(convention.result()) : run.results();
        ImmutableMap<Register, BigInteger> results =
                Maps.toMap(
                        inspected,
                        register ->
                                thread.getState()
                                        .inspectRegisterValue(register)
                                        .getUnsignedValue());
        ImmutableMap<Address, byte[]> reads =
                ImmutableMap.copyOf(
                        Maps.transformEntries(run.reads(), getSharedState()::inspectConcrete));
        return new Trace(run.id(), stop, thread.getCounter(), results, reads, recorder.activity());
    }

    private Trace.Stop execute(PcodeThread<byte[]> thread) {
        try {
            thread.run();
            throw new IllegalStateException("Thread " + thread.getName() + " ran past its stops");
        } catch (InterruptPcodeExecutionException _) {
            return new Trace.Stop.Returned();
        } catch (SuspendedPcodeExecutionException _) {
            return thread.getCounter().equals(layout.sentinel())
                    ? new Trace.Stop.Returned()
                    : new Trace.Stop.Exhausted();
        } catch (PcodeExecutionException exception) {
            return new Trace.Stop.Faulted(new Fault.Thrown(exception));
        }
    }
}
