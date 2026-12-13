package callgraph;

import module java.base;

import com.google.common.collect.ImmutableSetMultimap;

import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.Reference;

import headless.Script;

import objc.MessageStubs;

import util.CollectionUtils;

// --- [OPERATIONS] ----------------------------------------------------------------------

public final class Functions {
    public static final Comparator<Function> BY_ENTRY =
            Comparator.comparing(Function::getEntryPoint);

    private Functions() {}

    // --- [MEMBERS]

    public static Stream<Function> internal(Program program) {
        return CollectionUtils.asStream(program.getFunctionManager().getFunctions(true));
    }

    public static boolean isForwarder(Function function) {
        return function.isThunk() || MessageStubs.isStub(function);
    }

    public static boolean isDecompilable(Function function) {
        return !function.isExternal() && !isForwarder(function);
    }

    // --- [TARGETS]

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

    public static Stream<Function> callers(Function function) {
        Set<Function> seen = new HashSet<>();
        return Stream.iterate(
                        List.of(function),
                        Predicate.not(List::isEmpty),
                        level ->
                                level.stream()
                                        .filter(each -> each.equals(function) || isForwarder(each))
                                        .flatMap(each -> Stream.concat(Stream.of(each), thunks(each)))
                                        .filter(seen::add)
                                        .flatMap(each ->
                                                each.getCallingFunctions(Script.MONITOR.get()).stream())
                                        .toList())
                .skip(1)
                .flatMap(List::stream)
                .filter(Predicate.not(Functions::isForwarder))
                .distinct();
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

    // --- [REFERRERS]

    public static Stream<Function> referrers(Data data) {
        Program program = data.getProgram();
        return Stream.concat(
                        Stream.of(data),
                        CollectionUtils.asStream(data.getReferenceIteratorTo())
                                .map(Reference::getFromAddress)
                                .map(program.getListing()::getDataContaining)
                                .filter(Objects::nonNull))
                .map(Data::getReferenceIteratorTo)
                .flatMap(CollectionUtils::asStream)
                .map(Reference::getFromAddress)
                .map(program.getFunctionManager()::getFunctionContaining)
                .filter(Objects::nonNull)
                .distinct();
    }
}
