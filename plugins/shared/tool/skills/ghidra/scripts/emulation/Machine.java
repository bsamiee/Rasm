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
import ghidra.program.model.lang.Language;
import ghidra.program.model.lang.RegisterValue;
import ghidra.program.model.listing.Program;
import ghidra.util.NumericUtilities;

import headless.Result;

import util.CollectionUtils;

// --- [SERVICES] ------------------------------------------------------------------------

public final class Machine extends PcodeEmulator {
    private final Program program;
    private final Layout layout;
    private final Convention convention;
    private final Recorder recorder;
    private final InstructionCache cache;

    private Machine(
            Program program,
            Layout layout,
            Convention convention,
            Recorder recorder,
            InstructionCache cache) {
        super(program.getLanguage(), recorder);
        this.program = program;
        this.layout = layout;
        this.convention = convention;
        this.recorder = recorder;
        this.cache = cache;
    }

    public static Machine start(
            Program program,
            Layout layout,
            Convention convention,
            List<Stub> stubs,
            Map<String, String> effects) {
        var cache = new InstructionCache();
        var machine =
                new Machine(
                        program,
                        layout,
                        convention,
                        new Recorder(
                                program, Maps.uniqueIndex(stubs, Stub::address), convention, cache),
                        cache);
        stubs.forEach(stub -> {
            machine.inject(
                    stub.address(),
                    convention.stub(effects.getOrDefault(stub.name(), convention.fallback())));
            stub.slots()
                    .forEach(slot ->
                            machine.getSharedState()
                                    .setBigInteger(
                                            slot,
                                            program.getDefaultPointerSize(),
                                            stub.address().getOffsetAsBigInteger()));
        });
        machine.addBreakpoint(layout.sentinel(), "1:1");
        return machine;
    }

    // --- [DECODING]

    @Override
    protected BytesPcodeThread createThread(String name) {
        return new BytesPcodeThread(name, this) {
            @Override
            protected SleighInstructionDecoder createInstructionDecoder(
                    PcodeExecutorState<byte[]> sharedState) {
                return new CachingDecoder(
                        Machine.this.getLanguage(), sharedState, Machine.this.cache);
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
            return super.useCachedInstruction(address, context)
                    || cache.find(address, context)
                            .map(found -> {
                                block = found;
                                return super.useCachedInstruction(address, context);
                            })
                            .orElse(false);
        }

        @Override
        protected void parseNewBlock(Address address, RegisterValue context) {
            super.parseNewBlock(address, context);
            cache.put(address, context, block);
        }
    }

    // --- [RUNS]

    public Trace run(Launch launch) {
        String id = launch.id();
        Address entry = launch.target().entry();
        PcodeThread<byte[]> thread = newThread(id);
        thread.getExecutor().executeSleigh(convention.enter(layout));
        launch.state()
                .registers()
                .forEach((register, value) ->
                        thread.getState().setRegisterValue(new RegisterValue(register, value)));
        launch.state().memory().forEach(getSharedState()::setConcrete);
        thread.overrideCounter(entry);
        thread.overrideContext(program.getProgramContext().getDisassemblyContext(entry));
        recorder.begin(launch.target().steps());
        Trace.Outcome outcome = execute(thread);
        return new Trace(
                Stream.concat(
                                Stream.of(id, outcome.text()),
                                launch.probe().results().stream()
                                        .map(register ->
                                                String.format(
                                                        Locale.ROOT,
                                                        "%s=%#x",
                                                        register.getName(),
                                                        thread.getState()
                                                                .inspectRegisterValue(register)
                                                                .getUnsignedValue())))
                        .collect(Collectors.joining(" ")),
                recorder.calls().stream().map(call -> id + " " + call).toList(),
                launch.probe().reads().entrySet().stream()
                        .map(read ->
                                "%s %s %s"
                                        .formatted(
                                                id,
                                                read.getKey(),
                                                NumericUtilities.convertBytesToString(
                                                        getSharedState()
                                                                .inspectConcrete(
                                                                        read.getKey(),
                                                                        read.getValue()))))
                        .toList(),
                CollectionUtils.asStream(recorder.executed())
                        .map(range -> id + " " + range)
                        .toList(),
                CollectionUtils.asStream(recorder.uninitialized())
                        .map(range -> id + " " + range)
                        .toList(),
                recorder.userops().entrySet().stream()
                        .map(userop ->
                                "%s %s count=%s".formatted(id, userop.getKey(), userop.getValue()))
                        .toList());
    }

    private Trace.Outcome execute(PcodeThread<byte[]> thread) {
        try {
            thread.run();
            throw new IllegalStateException("Thread " + thread.getName() + " ran past its stops");
        } catch (InterruptPcodeExecutionException _) {
            return outcome(Trace.Stop.RETURNED, thread, Optional.empty());
        } catch (SuspendedPcodeExecutionException _) {
            return outcome(
                    thread.getCounter().equals(layout.sentinel())
                            ? Trace.Stop.RETURNED
                            : Trace.Stop.EXHAUSTED,
                    thread,
                    Optional.empty());
        } catch (PcodeExecutionException exception) {
            return outcome(Trace.Stop.FAULTED, thread, Optional.of(Result.cause(exception)));
        }
    }

    private Trace.Outcome outcome(
            Trace.Stop stop, PcodeThread<byte[]> thread, Optional<String> cause) {
        return new Trace.Outcome(stop, recorder.steps(), thread.getCounter(), cause);
    }
}
