package emulation;

import module java.base;

import com.google.common.collect.Maps;

import ghidra.pcode.emu.BytesPcodeThread;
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
import ghidra.program.model.lang.RegisterValue;
import ghidra.program.model.listing.Program;

import headless.Fault;

// --- [SERVICES] ------------------------------------------------------------------------

public final class Machine extends PcodeEmulator {
    private final Program program;
    private final Layout layout;
    private final Convention convention;
    private final Recorder recorder;

    public Machine(
            Program program,
            Layout layout,
            Convention convention,
            List<Stub> stubs,
            Map<String, String> effects) {
        var recorder = new Recorder(program, Maps.uniqueIndex(stubs, Stub::address), convention);
        this.program = program;
        this.layout = layout;
        this.convention = convention;
        this.recorder = recorder;
        super(program.getLanguage(), recorder);
        stubs.forEach(stub -> {
            inject(stub.address(), convention.stub(Optional.ofNullable(effects.get(stub.name()))));
            stub.slots()
                    .forEach(slot ->
                            getSharedState()
                                    .setBigInteger(
                                            slot,
                                            program.getDefaultPointerSize(),
                                            stub.address().getOffsetAsBigInteger()));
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
                return new CachingDecoder(
                        Machine.this.getLanguage(), sharedState, recorder.cache());
            }
        };
    }

    private static final class CachingDecoder extends SleighInstructionDecoder {
        private final InstructionCache cache;

        CachingDecoder(Language language, PcodeExecutorState<?> state, InstructionCache cache) {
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

    public Trace run(Launch launch) {
        Address entry = launch.target().entry();
        PcodeThread<byte[]> thread = newThread(launch.id());
        thread.getExecutor().executeSleigh(convention.enter(layout));
        launch.state()
                .registers()
                .forEach((register, value) ->
                        thread.getState().setRegisterValue(new RegisterValue(register, value)));
        launch.state().memory().forEach(getSharedState()::setConcrete);
        thread.overrideCounter(entry);
        thread.overrideContext(program.getProgramContext().getDisassemblyContext(entry));
        recorder.begin(launch.target().steps());
        Trace.Stop stop = execute(thread);
        return new Trace(
                launch.id(),
                stop,
                recorder.steps(),
                thread.getCounter(),
                Maps.toMap(
                        launch.probe().results(),
                        register -> thread.getState().inspectRegisterValue(register).getUnsignedValue()),
                Maps.toMap(
                        launch.probe().reads().keySet(),
                        address ->
                                getSharedState()
                                        .inspectConcrete(address, launch.probe().reads().get(address))),
                recorder.run());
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
