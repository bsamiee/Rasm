package callgraph;

import module java.base;

import com.google.common.collect.ImmutableSetMultimap;
import com.google.common.collect.Streams;
import com.google.common.graph.Traverser;

import ghidra.program.model.data.StringDataInstance;
import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.Reference;
import ghidra.program.util.DefinedDataIterator;

import headless.Script;

import objc.MessageStubs;

import util.CollectionUtils;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class Functions {

    // --- [FIELDS]

    public static final Comparator<Function> BY_ENTRY =
            Comparator.comparing(Function::getEntryPoint);

    // --- [CONSTRUCTION]

    private Functions() {}

    // --- [LISTING]

    public static Stream<Function> internal(Program program) {
        return CollectionUtils.asStream(program.getFunctionManager().getFunctions(true));
    }

    public static boolean isDecompilable(Function function) {
        return !function.isExternal() && !isForwarder(function);
    }

    public static List<String> names(Stream<Function> functions) {
        return functions.sorted(BY_ENTRY).map(function -> function.getName(true)).toList();
    }

    // --- [TARGETS]

    public static boolean isForwarder(Function function) {
        return function.isThunk() || MessageStubs.isStub(function);
    }

    public static Function thunked(Function function) {
        return function.isThunk() ? function.getThunkedFunction(true) : function;
    }

    public static Function target(Function function) {
        return thunked(
                MessageStubs.isStub(function)
                        ? function.getCalledFunctions(Script.MONITOR.get()).stream()
                                .min(BY_ENTRY)
                                .orElse(function)
                        : function);
    }

    public static Stream<Function> thunks(Function function) {
        return Stream.ofNullable(function.getFunctionThunkAddresses(true))
                .flatMap(Arrays::stream)
                .map(function.getProgram().getFunctionManager()::getFunctionAt)
                .filter(Objects::nonNull);
    }

    // --- [NEIGHBORS]

    public static Stream<Function> calling(Function function) {
        return function.getCallingFunctions(Script.MONITOR.get()).stream();
    }

    public static Stream<Function> callers(Function function) {
        return Streams.stream(
                        Traverser.<Function>forGraph(Functions::forwarders).breadthFirst(function))
                .flatMap(Functions::calling)
                .filter(Predicate.not(Functions::isForwarder))
                .distinct();
    }

    private static List<Function> forwarders(Function function) {
        return Stream.concat(thunks(function), calling(function).filter(Functions::isForwarder))
                .toList();
    }

    public static Stream<Function> callees(Function function) {
        return function.getCalledFunctions(Script.MONITOR.get()).stream()
                .map(Functions::target)
                .distinct();
    }

    public static ImmutableSetMultimap<Function, Function> calls(Collection<Function> callers) {
        return callers.stream()
                .collect(
                        ImmutableSetMultimap.flatteningToImmutableSetMultimap(
                                caller -> caller, Functions::callees));
    }

    // --- [STRINGS]

    public static Stream<Data> strings(Program program) {
        return CollectionUtils.asStream(
                DefinedDataIterator.byDataInstance(program, StringDataInstance::isString));
    }

    public static Stream<Function> referrers(Data data) {
        Program program = data.getProgram();
        Stream<Data> structs =
                CollectionUtils.asStream(data.getReferenceIteratorTo())
                        .map(Reference::getFromAddress)
                        .map(program.getListing()::getDataContaining)
                        .filter(Objects::nonNull);
        return Stream.concat(Stream.of(data), structs)
                .map(Data::getReferenceIteratorTo)
                .flatMap(CollectionUtils::asStream)
                .map(Reference::getFromAddress)
                .map(program.getFunctionManager()::getFunctionContaining)
                .filter(Objects::nonNull)
                .distinct();
    }
}
