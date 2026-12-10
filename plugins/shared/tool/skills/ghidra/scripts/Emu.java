import com.google.common.collect.ImmutableMap;
import com.google.common.collect.ImmutableMultiset;
import com.google.common.collect.Maps;
import com.google.common.collect.Multiset;
import com.google.common.collect.Sets;
import com.google.common.collect.Streams;
import com.google.common.collect.TreeMultiset;
import com.google.gson.Gson;
import com.google.gson.JsonParseException;

import ghidra.app.plugin.processors.sleigh.SleighLanguage;
import ghidra.app.script.GhidraScript;
import ghidra.pcode.emu.PcodeEmulationCallbacks;
import ghidra.pcode.emu.PcodeEmulator;
import ghidra.pcode.emu.PcodeThread;
import ghidra.pcode.exec.PcodeExecutionException;
import ghidra.pcode.exec.PcodeExecutorStatePiece;
import ghidra.pcode.exec.PcodeExecutorStatePiece.Reason;
import ghidra.pcode.exec.PcodeExpression;
import ghidra.pcode.exec.PcodeFrame;
import ghidra.pcode.exec.PcodeProgram;
import ghidra.pcode.exec.PcodeStateCallbacks;
import ghidra.pcode.exec.PcodeUseropLibrary;
import ghidra.pcode.exec.SleighProgramCompiler;
import ghidra.pcode.utils.Utils;
import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSet;
import ghidra.program.model.address.AddressSetView;
import ghidra.program.model.address.AddressSpace;
import ghidra.program.model.data.DataType;
import ghidra.program.model.lang.CompilerSpec;
import ghidra.program.model.lang.PrototypeModel;
import ghidra.program.model.lang.Register;
import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Instruction;
import ghidra.program.model.listing.Program;
import ghidra.program.model.mem.Memory;
import ghidra.program.model.mem.MemoryAccessException;
import ghidra.program.model.mem.MemoryBlock;
import ghidra.program.model.pcode.PcodeOp;
import ghidra.program.model.symbol.Reference;
import ghidra.util.NumericUtilities;

import headless.Arguments;
import headless.Functions;
import headless.Report;

import util.CollectionUtils;

import java.io.IOException;
import java.math.BigInteger;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Objects;
import java.util.Optional;
import java.util.Set;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Function;
import java.util.function.Predicate;
import java.util.stream.Collectors;
import java.util.stream.Gatherer;
import java.util.stream.Gatherers;
import java.util.stream.LongStream;
import java.util.stream.Stream;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Emu extends GhidraScript {

    // --- [PLANS]

    record Plan(long steps, Map<String, String> stubs, List<Run> runs) {
        Plan {
            stubs = Objects.requireNonNullElse(stubs, Map.of());
            runs = Objects.requireNonNullElse(runs, List.of());
        }
    }

    record Run(
            String id,
            String entry,
            boolean keep,
            Long steps,
            Map<String, String> registers,
            Map<String, String> memory,
            Map<String, Integer> reads,
            List<String> results) {
        Run {
            registers = Objects.requireNonNullElse(registers, Map.of());
            memory = Objects.requireNonNullElse(memory, Map.of());
            reads = Objects.requireNonNullElse(reads, Map.of());
            results = Objects.requireNonNullElse(results, List.of());
        }
    }

    record Prepared(
            Run run,
            Address entry,
            long steps,
            Map<Register, BigInteger> registers,
            Map<Address, byte[]> memory,
            Map<Address, Integer> reads,
            List<Register> results) {}

    // --- [CONVENTION]

    record Convention(String target, int size, int push, String stack, int pop, Register result) {
        static Report.Result<Convention> of(Program program) {
            CompilerSpec spec = program.getCompilerSpec();
            PrototypeModel model = spec.getDefaultCallingConvention();
            String stack = spec.getStackPointer().getName();
            int pop =
                    model.getExtrapop() == PrototypeModel.UNKNOWN_EXTRAPOP
                            ? model.getStackshift()
                            : model.getExtrapop();
            Register result =
                    model
                            .getStorageLocations(
                                    program,
                                    new DataType[] {program.getDataTypeManager().getPointer(null)},
                                    false,
                                    false)[0]
                            .getRegister();
            return CollectionUtils.asStream(program.getListing().getInstructions(true))
                    .filter(instruction -> instruction.getFlowType().isCall())
                    .flatMap(instruction ->
                            Arrays.stream(instruction.getPcode())
                                    .gather(Gatherers.windowSliding(2))
                                    .filter(pair -> pair.getLast().getOpcode() == PcodeOp.CALL)
                                    .map(List::getFirst)
                                    .filter(op ->
                                            op.getOpcode() == PcodeOp.STORE
                                                    || (op.getOutput() != null
                                                            && op.getOutput().isRegister())))
                    .findFirst()
                    .<Report.Result<Convention>>map(op -> {
                        boolean register = op.getOpcode() != PcodeOp.STORE;
                        int size = register ? op.getOutput().getSize() : op.getInput(2).getSize();
                        return new Report.Success<>(
                                new Convention(
                                        register
                                                ? program.getRegister(op.getOutput()).getName()
                                                : String.format(
                                                        Locale.ROOT,
                                                        "*[%s]:%d %s",
                                                        spec.getStackBaseSpace().getName(),
                                                        size,
                                                        stack),
                                        size,
                                        register ? 0 : size,
                                        stack,
                                        pop,
                                        result));
                    })
                    .orElseGet(() ->
                            new Report.Failure<>(
                                    "Program `%s` holds no call storing its return address"
                                            .formatted(program.getName())));
        }

        String stub(String effect) {
            return String.format(
                    Locale.ROOT,
                    "%s\nlocal target:%d = %s;\n%s = %s + %d;\nreturn [target];",
                    effect,
                    size,
                    target,
                    stack,
                    stack,
                    pop);
        }

        String fallback() {
            return result.getName() + " = 0;";
        }

        String enter(Layout layout) {
            return String.format(
                    Locale.ROOT,
                    "%s = 0x%x;\n%s = 0x%x;",
                    stack,
                    layout.top().getOffset() - push,
                    target,
                    layout.sentinel().getOffset());
        }
    }

    record Layout(Address sentinel, Address traps, Address top) {
        static Layout of(Program program) {
            AddressSpace space = program.getAddressFactory().getDefaultAddressSpace();
            long end =
                    Arrays.stream(program.getMemory().getBlocks())
                            .map(MemoryBlock::getEnd)
                            .filter(address -> address.getAddressSpace().equals(space))
                            .mapToLong(Address::getOffset)
                            .max()
                            .orElse(0);
            long region = 0x100_0000L;
            long base = (end / region + 1) * region;
            return new Layout(
                    space.getAddress(base),
                    space.getAddress(base + 0x1000L),
                    space.getAddress(base + region));
        }

        List<String> rows() {
            return List.of("sentinel " + sentinel, "traps " + traps, "stack " + top);
        }
    }

    // --- [STUBS]

    record Stub(Address address, String name, List<Address> slots) {
        String row(Map<String, String> effects) {
            return "%s %s %s%s"
                    .formatted(
                            address,
                            name,
                            effects.containsKey(name) ? "requested" : "fallback",
                            slots.stream()
                                    .map(slot -> " slot=" + slot)
                                    .collect(Collectors.joining()));
        }
    }

    private static Stream<Stub> stubs(Program program, Layout layout) {
        Stream<Stub> thunks =
                Functions.internal(program)
                        .filter(function -> Functions.thunked(function).isExternal())
                        .map(thunk ->
                                new Stub(
                                        thunk.getEntryPoint(),
                                        Functions.thunked(thunk).getName(),
                                        List.of()));
        Stream<Stub> pointed =
                Streams.mapWithIndex(
                        CollectionUtils.asStream(
                                        program.getFunctionManager().getExternalFunctions())
                                .map(external ->
                                        Map.entry(
                                                external.getName(),
                                                CollectionUtils.asStream(
                                                                program.getReferenceManager()
                                                                        .getReferencesTo(
                                                                                external
                                                                                        .getEntryPoint()))
                                                        .map(Reference::getFromAddress)
                                                        .map(program.getListing()::getDataAt)
                                                        .filter(Objects::nonNull)
                                                        .filter(Data::isPointer)
                                                        .map(Data::getAddress)
                                                        .toList()))
                                .filter(entry -> !entry.getValue().isEmpty()),
                        (entry, index) ->
                                new Stub(
                                        layout.traps().add(index * 0x10L),
                                        entry.getKey(),
                                        entry.getValue()));
        return Stream.concat(thunks, pointed);
    }

    // --- [TRACE]

    enum Stop {
        RETURNED,
        EXHAUSTED,
        FAULTED
    }

    record Outcome(Stop stop, long steps, Address counter, Optional<String> cause) {
        String text() {
            String state =
                    String.format(
                            Locale.ROOT,
                            "%s steps=%d pc=%s",
                            stop.name().toLowerCase(Locale.ROOT),
                            steps,
                            counter);
            return cause.map(text -> state + ": " + text).orElse(state);
        }
    }

    record Trace(
            String run,
            List<String> calls,
            List<String> reads,
            List<String> executed,
            List<String> uninitialized,
            List<String> userops) {}

    static final class Recorder implements PcodeEmulationCallbacks<byte[]> {
        private final Memory memory;
        private final AddressSetView loaded;
        private final Map<Address, Stub> stubs;
        private final PcodeExpression target;
        private final List<String> calls = new ArrayList<>();
        private final AddressSet executed = new AddressSet();
        private final AddressSet uninitialized = new AddressSet();
        private final Multiset<String> userops = TreeMultiset.create();
        private long step;

        Recorder(Program program, Map<Address, Stub> stubs, Convention convention) {
            this.memory = program.getMemory();
            this.loaded = program.getMemory().getLoadedAndInitializedAddressSet();
            this.stubs = stubs;
            this.target =
                    SleighProgramCompiler.compileExpression(
                            (SleighLanguage) program.getLanguage(), convention.target());
        }

        Outcome execute(PcodeThread<byte[]> thread, long budget, Address sentinel) {
            calls.clear();
            executed.clear();
            uninitialized.clear();
            userops.clear();
            step = 0;
            try {
                LongStream.range(0, budget)
                        .takeWhile(_ -> !thread.getCounter().equals(sentinel))
                        .forEach(_ -> {
                            thread.stepInstruction();
                            step++;
                        });
            } catch (PcodeExecutionException exception) {
                return new Outcome(
                        Stop.FAULTED,
                        step,
                        thread.getCounter(),
                        Optional.ofNullable(exception.getMessage())
                                .or(() -> Optional.of(exception.toString())));
            }
            return new Outcome(
                    thread.getCounter().equals(sentinel) ? Stop.RETURNED : Stop.EXHAUSTED,
                    step,
                    thread.getCounter(),
                    Optional.empty());
        }

        @Override
        public <A, U> AddressSetView readUninitialized(
                PcodeThread<byte[]> thread,
                PcodeExecutorStatePiece<A, U> piece,
                AddressSetView set,
                Reason reason) {
            if (set.isEmpty() || !set.getMinAddress().getAddressSpace().isMemorySpace()) {
                return set;
            }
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
            Optional.of(missing)
                    .filter(_ -> reason == Reason.EXECUTE_READ)
                    .ifPresent(uninitialized::add);
            return missing;
        }

        @Override
        public void beforeExecuteInject(
                PcodeThread<byte[]> thread, Address address, PcodeProgram program) {
            Optional.ofNullable(stubs.get(address))
                    .ifPresent(stub -> {
                        byte[] value = target.evaluate(thread.getExecutor());
                        calls.add(
                                String.format(
                                        Locale.ROOT,
                                        "%d %s from %s",
                                        step,
                                        stub.name(),
                                        address.getNewAddress(
                                                Utils.bytesToLong(
                                                        value,
                                                        value.length,
                                                        thread.getLanguage().isBigEndian()))));
                    });
        }

        @Override
        public void afterExecuteInstruction(PcodeThread<byte[]> thread, Instruction instruction) {
            executed.add(instruction.getMinAddress(), instruction.getMaxAddress());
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

    // --- [PREPARATION]

    private static <K, V, R> Report.Result<Map<K, V>> entries(
            Map<String, R> raw,
            Function<String, Report.Result<K>> key,
            Function<R, Report.Result<V>> parse) {
        return Report.all(
                        raw.entrySet().stream()
                                .map(each ->
                                        key.apply(each.getKey())
                                                .zip(parse.apply(each.getValue()), Map::entry)))
                .map(pairs ->
                        pairs.stream()
                                .collect(
                                        ImmutableMap.toImmutableMap(
                                                Map.Entry::getKey,
                                                Map.Entry::getValue,
                                                (first, _) -> first)));
    }

    private Report.Result<Address> address(String text) {
        return Optional.ofNullable(currentProgram.getAddressFactory().getAddress(text))
                .<Report.Result<Address>>map(Report.Success::new)
                .orElseGet(() -> new Report.Failure<>("`%s` names no address".formatted(text)));
    }

    private Report.Result<Address> entry(String text) {
        return text.startsWith("0x")
                ? address(text)
                : Arguments.functions(text, currentProgram)
                        .flatMap(found ->
                                found.size() == 1
                                        ? new Report.Success<>(found.getFirst().getEntryPoint())
                                        : new Report.Failure<>(
                                                String.format(
                                                        Locale.ROOT,
                                                        "Entry `%s` matches %d functions",
                                                        text,
                                                        found.size())));
    }

    private Report.Result<Prepared> prepare(
            long index, Run run, long steps, Convention convention, Multiset<String> ids) {
        Report.Result<String> id =
                Optional.ofNullable(run.id())
                        .filter(Predicate.not(String::isBlank))
                        .<Report.Result<String>>map(name ->
                                ids.count(name) > 1
                                        ? new Report.Failure<>(
                                                "Id `%s` repeats in another run".formatted(name))
                                        : new Report.Success<>(name))
                        .orElseGet(() -> new Report.Failure<>("Id is absent"));
        Function<String, Report.Result<Register>> register =
                name ->
                        Optional.ofNullable(currentProgram.getLanguage().getRegister(name))
                                .<Report.Result<Register>>map(Report.Success::new)
                                .orElseGet(() ->
                                        new Report.Failure<>(
                                                "`%s` names no register".formatted(name)));
        Function<String, Report.Result<BigInteger>> number =
                text -> {
                    try {
                        return new Report.Success<>(NumericUtilities.decodeBigInteger(text));
                    } catch (NumberFormatException exception) {
                        return new Report.Failure<>("`%s` is no number".formatted(text));
                    }
                };
        Function<String, Report.Result<byte[]>> bytes =
                text ->
                        Optional.ofNullable(NumericUtilities.convertStringToBytes(text))
                                .<Report.Result<byte[]>>map(Report.Success::new)
                                .orElseGet(() ->
                                        new Report.Failure<>(
                                                "`%s` is no hex bytes".formatted(text)));
        Report.Result<Address> entry =
                Optional.ofNullable(run.entry())
                        .map(this::entry)
                        .orElseGet(() -> new Report.Failure<>("Entry is absent"));
        Report.Result<Map<Register, BigInteger>> registers =
                entries(run.registers(), register, number);
        Report.Result<Map<Address, byte[]>> memory = entries(run.memory(), this::address, bytes);
        Report.Result<Map<Address, Integer>> reads =
                entries(
                        run.reads(),
                        this::address,
                        length ->
                                Optional.ofNullable(length)
                                        .filter(count -> count > 0)
                                        .<Report.Result<Integer>>map(Report.Success::new)
                                        .orElseGet(() ->
                                                new Report.Failure<>(
                                                        "Read length `%s` is no count"
                                                                .formatted(length))));
        Report.Result<List<Register>> results =
                run.results().isEmpty()
                        ? new Report.Success<>(List.of(convention.result()))
                        : Report.all(run.results().stream().map(register));
        return id instanceof Report.Success(_)
                        && entry instanceof Report.Success(var address)
                        && registers instanceof Report.Success(var values)
                        && memory instanceof Report.Success(var cells)
                        && reads instanceof Report.Success(var lengths)
                        && results instanceof Report.Success(var outputs)
                ? new Report.Success<>(
                        new Prepared(
                                run,
                                address,
                                Objects.requireNonNullElse(run.steps(), steps),
                                values,
                                cells,
                                lengths,
                                outputs))
                : new Report.Failure<>(
                        Stream.of(id, entry, registers, memory, reads, results)
                                .flatMap(Report.Result::failures)
                                .flatMap(String::lines)
                                .map(line -> String.format(Locale.ROOT, "Run %d: %s", index, line))
                                .collect(Collectors.joining("\n")));
    }

    // --- [EXECUTION]

    private PcodeEmulator machine(
            Recorder recorder, Convention convention, Map<String, String> effects) {
        var emulator = new PcodeEmulator(currentProgram.getLanguage(), recorder);
        recorder.stubs.forEach((address, stub) -> {
            emulator.inject(
                    address,
                    convention.stub(effects.getOrDefault(stub.name(), convention.fallback())));
            stub.slots()
                    .forEach(slot ->
                            emulator.getSharedState()
                                    .setBigInteger(
                                            slot,
                                            currentProgram.getDefaultPointerSize(),
                                            address.getOffsetAsBigInteger()));
        });
        return emulator;
    }

    @Override
    public void run() throws Exception {
        var usage = new Arguments.Usage(getScriptName(), "<out> <plan>");
        String[] args = getScriptArgs();
        Path out = usage.out(args);
        List<String> operands = usage.operands(args);
        Plan plan =
                usage.values(
                                Stream.concat(
                                        Stream.of(operands.size())
                                                .filter(count -> count != 1)
                                                .<Report.Result<Plan>>map(count ->
                                                        new Report.Failure<>(
                                                                String.format(
                                                                        Locale.ROOT,
                                                                        "Arguments name %d plans",
                                                                        count))),
                                        operands.stream()
                                                .limit(1)
                                                .<Report.Result<Plan>>map(file -> {
                                                    try {
                                                        return Optional.ofNullable(
                                                                        new Gson()
                                                                                .fromJson(
                                                                                        Files
                                                                                                .readString(
                                                                                                        Path
                                                                                                                .of(
                                                                                                                        file)),
                                                                                        Plan.class))
                                                                .filter(parsed ->
                                                                        parsed.steps() > 0)
                                                                .<Report.Result<Plan>>map(
                                                                        Report.Success::new)
                                                                .orElseGet(() ->
                                                                        new Report.Failure<>(
                                                                                "Plan `%s` sets no positive steps"
                                                                                        .formatted(
                                                                                                file)));
                                                    } catch (IOException
                                                            | JsonParseException exception) {
                                                        return new Report.Failure<>(
                                                                "Plan `%s` is unreadable, %s"
                                                                        .formatted(
                                                                                file, exception));
                                                    }
                                                })))
                        .getFirst();
        var layout = Layout.of(currentProgram);
        Convention convention = usage.values(Stream.of(Convention.of(currentProgram))).getFirst();
        List<Stub> stubs = stubs(currentProgram, layout).toList();
        Set<String> names = stubs.stream().map(Stub::name).collect(Collectors.toUnmodifiableSet());
        Multiset<String> ids =
                plan.runs().stream()
                        .map(Run::id)
                        .filter(Objects::nonNull)
                        .collect(ImmutableMultiset.toImmutableMultiset());
        List<Prepared> runs =
                usage.values(
                        Stream.concat(
                                Sets.difference(plan.stubs().keySet(), names).stream()
                                        .map(name ->
                                                new Report.Failure<Prepared>(
                                                        "Stub `%s` names no external function"
                                                                .formatted(name))),
                                Streams.mapWithIndex(
                                        plan.runs().stream(),
                                        (run, index) ->
                                                prepare(
                                                        index,
                                                        run,
                                                        plan.steps(),
                                                        convention,
                                                        ids))));
        var recorder =
                new Recorder(currentProgram, Maps.uniqueIndex(stubs, Stub::address), convention);
        Gatherer.Integrator.Greedy<AtomicReference<PcodeEmulator>, Prepared, Trace> execute =
                (current, prepared, downstream) -> {
                    String id = prepared.run().id();
                    PcodeEmulator emulator =
                            current.updateAndGet(previous ->
                                    Optional.ofNullable(previous)
                                            .filter(_ -> prepared.run().keep())
                                            .orElseGet(() ->
                                                    machine(recorder, convention, plan.stubs())));
                    PcodeThread<byte[]> thread = emulator.newThread(id);
                    thread.getExecutor().executeSleigh(convention.enter(layout));
                    prepared.registers()
                            .forEach((register, value) ->
                                    thread.getState()
                                            .setBigInteger(
                                                    register.getAddress(),
                                                    register.getMinimumByteSize(),
                                                    value));
                    prepared.memory().forEach(emulator.getSharedState()::setConcrete);
                    thread.overrideCounter(prepared.entry());
                    Optional.ofNullable(
                                    currentProgram
                                            .getProgramContext()
                                            .getDisassemblyContext(prepared.entry()))
                            .ifPresentOrElse(
                                    thread::overrideContext, thread::overrideContextWithDefault);
                    Outcome outcome = recorder.execute(thread, prepared.steps(), layout.sentinel());
                    String values =
                            prepared.results().stream()
                                    .map(result ->
                                            String.format(
                                                    Locale.ROOT,
                                                    " %s=%#x",
                                                    result.getName(),
                                                    thread.getState()
                                                            .inspectBigInteger(
                                                                    result.getAddress(),
                                                                    result.getMinimumByteSize())))
                                    .collect(Collectors.joining());
                    List<String> reads =
                            prepared.reads().entrySet().stream()
                                    .map(read ->
                                            "%s %s %s"
                                                    .formatted(
                                                            id,
                                                            read.getKey(),
                                                            NumericUtilities.convertBytesToString(
                                                                    emulator.getSharedState()
                                                                            .inspectConcrete(
                                                                                    read.getKey(),
                                                                                    read
                                                                                            .getValue()))))
                                    .toList();
                    return downstream.push(
                            new Trace(
                                    "%s %s%s".formatted(id, outcome.text(), values),
                                    recorder.calls.stream().map(call -> id + " " + call).toList(),
                                    reads,
                                    Streams.stream(recorder.executed)
                                            .map(range -> id + " " + range)
                                            .toList(),
                                    Streams.stream(recorder.uninitialized)
                                            .map(range -> id + " " + range)
                                            .toList(),
                                    recorder.userops.entrySet().stream()
                                            .map(userop ->
                                                    String.format(
                                                            Locale.ROOT,
                                                            "%s %s count=%d",
                                                            id,
                                                            userop.getElement(),
                                                            userop.getCount()))
                                            .toList()));
                };
        List<Trace> traces =
                runs.stream()
                        .takeWhile(_ -> !monitor.isCancelled())
                        .gather(Gatherer.ofSequential(AtomicReference::new, execute))
                        .toList();
        monitor.checkCancelled();
        var sections =
                List.of(
                        Report.Section.rows("LAYOUT", layout.rows()),
                        Report.Section.rows(
                                "STUBS",
                                stubs.stream().map(stub -> stub.row(plan.stubs())).toList()),
                        Report.Section.rows("RUNS", traces.stream().map(Trace::run).toList()),
                        Report.Section.rows(
                                "CALLS",
                                traces.stream().map(Trace::calls).flatMap(List::stream).toList()),
                        Report.Section.rows(
                                "READS",
                                traces.stream().map(Trace::reads).flatMap(List::stream).toList()),
                        Report.Section.rows(
                                "EXECUTED",
                                traces.stream()
                                        .map(Trace::executed)
                                        .flatMap(List::stream)
                                        .toList()),
                        Report.Section.rows(
                                "UNINITIALIZED",
                                traces.stream()
                                        .map(Trace::uninitialized)
                                        .flatMap(List::stream)
                                        .toList()),
                        Report.Section.rows(
                                "USEROPS",
                                traces.stream()
                                        .map(Trace::userops)
                                        .flatMap(List::stream)
                                        .toList()));
        println(Report.write(out, currentProgram, sections, operands));
    }
}
