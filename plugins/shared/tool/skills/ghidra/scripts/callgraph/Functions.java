package callgraph;

import module java.base;

import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.Reference;
import ghidra.util.task.TaskMonitor;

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
        Set<Function> seen = new HashSet<>();
        return thunked(
                Stream.iterate(
                                Optional.of(function),
                                Optional::isPresent,
                                current ->
                                        current.filter(each ->
                                                        MessageStubs.isStub(each) && seen.add(each))
                                                .flatMap(stub ->
                                                        stub
                                                                .getCalledFunctions(
                                                                        TaskMonitor.DUMMY)
                                                                .stream()
                                                                .min(BY_ENTRY)))
                        .map(Optional::orElseThrow)
                        .reduce((_, next) -> next)
                        .orElse(function));
    }

    public static Stream<Function> thunks(Function function) {
        return Stream.ofNullable(function.getFunctionThunkAddresses(true))
                .flatMap(Arrays::stream)
                .map(function.getProgram().getFunctionManager()::getFunctionAt)
                .filter(Objects::nonNull);
    }

    // --- [NEIGHBORS]

    public static Stream<Function> callers(Function function, TaskMonitor monitor) {
        Set<Function> seen = new HashSet<>();
        UnaryOperator<List<Function>> calling =
                frontier ->
                        frontier.stream()
                                .flatMap(each -> Stream.concat(Stream.of(each), thunks(each)))
                                .filter(seen::add)
                                .flatMap(each -> each.getCallingFunctions(monitor).stream())
                                .toList();
        return Stream.iterate(
                        calling.apply(List.of(function)),
                        Predicate.not(List::isEmpty),
                        level ->
                                calling.apply(
                                        level.stream().filter(Functions::isForwarder).toList()))
                .flatMap(List::stream)
                .filter(Predicate.not(Functions::isForwarder))
                .distinct();
    }

    public static Stream<Function> callees(Function function, TaskMonitor monitor) {
        return function.getCalledFunctions(monitor).stream().map(Functions::target).distinct();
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
