import module java.base;

import com.google.common.collect.Iterables;
import com.google.common.collect.Streams;

import ghidra.app.decompiler.ClangToken;
import ghidra.app.decompiler.ClangTypeToken;
import ghidra.app.decompiler.ClangVariableToken;
import ghidra.app.decompiler.DecompileResults;
import ghidra.app.script.GhidraScript;
import ghidra.program.database.data.DataTypeUtilities;
import ghidra.program.model.address.Address;
import ghidra.program.model.data.Composite;
import ghidra.program.model.data.DataType;
import ghidra.program.model.data.DataTypeWriter;
import ghidra.program.model.data.Enum;
import ghidra.program.model.data.TypeDef;
import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Function;
import ghidra.program.model.pcode.HighFunctionDBUtil;
import ghidra.program.model.pcode.HighLocal;
import ghidra.program.model.pcode.HighSymbol;
import ghidra.program.model.pcode.Varnode;

import headless.Arguments;
import headless.Functions;
import headless.Report;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Decompile extends GhidraScript {

    // --- [RESULTS]

    private record Decompiled(
            String body, List<Map.Entry<Address, String>> globals, List<DataType> types) {}

    private Decompiled read(DecompileResults results) {
        Iterable<ClangToken> tokens = () -> results.getCCodeMarkup().tokenIterator(true);
        return new Decompiled(
                results.getDecompiledFunction().getC().strip(),
                Streams.stream(Iterables.filter(tokens, ClangVariableToken.class))
                        .flatMap(token ->
                                Stream.concat(
                                                Stream.ofNullable(token.getVarnode())
                                                        .map(Varnode::getAddress),
                                                Stream.ofNullable(token.getPcodeOp())
                                                        .filter(_ ->
                                                                !(token.getHighVariable()
                                                                        instanceof HighLocal))
                                                        .map(op ->
                                                                HighFunctionDBUtil
                                                                        .getSpacebaseReferenceAddress(
                                                                                getAddressFactory(),
                                                                                op)))
                                        .filter(Objects::nonNull)
                                        .filter(Address::isMemoryAddress)
                                        .limit(1)
                                        .map(address -> Map.entry(address, token)))
                        .collect(
                                Collectors.toCollection(
                                        () -> new TreeSet<>(Map.Entry.comparingByKey())))
                        .stream()
                        .map(entry -> {
                            Address address = entry.getKey();
                            ClangVariableToken token = entry.getValue();
                            var data = Optional.ofNullable(getDataAt(address));
                            DataType type =
                                    Optional.ofNullable(
                                                    token.getHighSymbol(
                                                            token.getClangFunction()
                                                                    .getHighFunction()))
                                            .map(HighSymbol::getDataType)
                                            .or(() -> data.map(Data::getDataType))
                                            .orElse(DataType.DEFAULT);
                            String declared =
                                    "// %s %s %s"
                                            .formatted(
                                                    address,
                                                    type.getDisplayName(),
                                                    token.getText());
                            return Map.entry(
                                    address,
                                    data.map(Data::getDefaultValueRepresentation)
                                            .filter(Predicate.not(String::isEmpty))
                                            .map(value -> declared + " = " + value)
                                            .orElse(declared));
                        })
                        .toList(),
                Streams.stream(Iterables.filter(tokens, ClangTypeToken.class))
                        .map(ClangTypeToken::getDataType)
                        .map(DataTypeUtilities::getBaseDataType)
                        .filter(type ->
                                type instanceof Composite
                                        || type instanceof Enum
                                        || type instanceof TypeDef)
                        .distinct()
                        .toList());
    }

    // --- [SELECTION]

    private static Stream<Map.Entry<Function, String>> expand(
            Set<Function> seen,
            List<Function> seeds,
            java.util.function.Function<Function, Stream<Function>> neighbors,
            String role,
            int depth) {
        return Streams.mapWithIndex(
                        Stream.iterate(
                                        seeds,
                                        Predicate.not(List::isEmpty),
                                        frontier ->
                                                frontier.stream()
                                                        .flatMap(neighbors)
                                                        .filter(seen::add)
                                                        .filter(Functions::isDecompilable)
                                                        .sorted(Functions.BY_ENTRY)
                                                        .toList())
                                .limit(depth + 1L),
                        (frontier, level) ->
                                frontier.stream()
                                        .map(function -> Map.entry(function, role + ":" + level)))
                .skip(1)
                .flatMap(entries -> entries);
    }

    // --- [EXECUTION]

    @Override
    public void run() throws Exception {
        Arguments.Request request =
                Arguments.parse(
                        getScriptName(),
                        EnumSet.allOf(Arguments.Setting.class),
                        currentProgram,
                        getScriptArgs());
        Set<Function> seen = new HashSet<>(request.seeds());
        List<Map.Entry<Function, String>> roles =
                Streams.concat(
                                request.seeds().stream().map(seed -> Map.entry(seed, "seed")),
                                expand(
                                        seen,
                                        request.seeds(),
                                        function -> Functions.callees(function, monitor),
                                        "callee",
                                        Arguments.Setting.CALLEES.read(request.settings())),
                                expand(
                                        seen,
                                        request.seeds(),
                                        function -> Functions.callers(function, monitor),
                                        "caller",
                                        Arguments.Setting.CALLERS.read(request.settings())))
                        .toList();
        SequencedMap<Function, Report.Result<Decompiled>> results =
                Functions.decompile(
                        currentProgram,
                        roles.stream()
                                .map(Map.Entry::getKey)
                                .filter(Functions::isDecompilable)
                                .toList(),
                        request.settings(),
                        this::read,
                        monitor);
        List<Report.Result<String>> blocks =
                roles.stream()
                        .<Report.Result<String>>map(entry -> {
                            Function function = entry.getKey();
                            Address address = function.getEntryPoint();
                            String name = function.getName(true);
                            return switch (results.get(function)) {
                                case null ->
                                        new Report.Success<>(
                                                "%s\n// %s %s -> %s"
                                                        .formatted(
                                                                Report.subdivider(name),
                                                                address,
                                                                function.isThunk()
                                                                        ? "thunk"
                                                                        : "stub",
                                                                Functions.target(function)
                                                                        .getName(true)));
                                case Report.Success(var decompiled) -> {
                                    List<String> names =
                                            Functions.callers(function, monitor)
                                                    .filter(caller ->
                                                            results.get(caller)
                                                                    instanceof Report.Success<?>)
                                                    .sorted(Functions.BY_ENTRY)
                                                    .map(caller -> caller.getName(true))
                                                    .toList();
                                    yield new Report.Success<>(
                                            "%s\n// %s size=%s %s callers=%s%s\n%s"
                                                    .formatted(
                                                            Report.subdivider(name),
                                                            address,
                                                            function.getBody().getNumAddresses(),
                                                            entry.getValue(),
                                                            names.size(),
                                                            names.isEmpty()
                                                                    ? ""
                                                                    : ": "
                                                                            + String.join(
                                                                                    ", ", names),
                                                            decompiled.body()));
                                }
                                case Report.Failure(var cause) ->
                                        new Report.Failure<>(
                                                "%s %s %s: %s"
                                                        .formatted(
                                                                address,
                                                                name,
                                                                entry.getValue(),
                                                                cause));
                            };
                        })
                        .toList();
        List<String> globals =
                results.values().stream()
                        .flatMap(Report.Result::values)
                        .map(Decompiled::globals)
                        .flatMap(List::stream)
                        .collect(
                                Collectors.toCollection(
                                        () -> new TreeSet<>(Map.Entry.comparingByKey())))
                        .stream()
                        .map(Map.Entry::getValue)
                        .toList();
        SortedSet<DataType> types =
                results.values().stream()
                        .flatMap(Report.Result::values)
                        .map(Decompiled::types)
                        .flatMap(List::stream)
                        .collect(
                                Collectors.toCollection(() ->
                                        new TreeSet<>(
                                                Comparator.comparing(DataType::getPathName))));
        var declarations = new StringWriter();
        new DataTypeWriter(currentProgram.getDataTypeManager(), declarations)
                .write(List.copyOf(types), monitor);
        var sections =
                List.of(
                        Report.Section.rows(
                                "FUNCTIONS",
                                blocks.stream().flatMap(Report.Result::values).toList()),
                        Report.Section.comments(
                                "FAILED",
                                blocks.stream().flatMap(Report.Result::failures).toList()),
                        Report.Section.rows("GLOBALS", globals),
                        new Report.Section(
                                "TYPES", types.size(), declarations.toString().lines().toList()));
        println(Report.write(request.out(), currentProgram, sections, request.arguments()));
    }
}
