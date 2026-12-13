import module java.base;

import callgraph.Functions;

import com.google.common.collect.ImmutableSetMultimap;

import ghidra.program.model.listing.Function;
import ghidra.program.model.symbol.Reference;

import headless.Report;
import headless.Script;
import headless.Usage;

import util.CollectionUtils;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Graph extends Script {
    @Override
    protected String body() throws IOException {
        Path out = new Usage(getScriptName(), "out", "").only(getScriptArgs());
        List<Function> functions =
                Functions.internal(currentProgram).filter(Functions::isDecompilable).toList();
        ImmutableSetMultimap<Function, Function> calls = Functions.calls(functions);
        var report =
                new Report(
                        currentProgram,
                        List.of(
                                Report.Section.rows(
                                        "CALLS",
                                        functions.stream()
                                                .flatMap(caller ->
                                                        calls.get(caller).stream()
                                                                .sorted(Functions.BY_ENTRY)
                                                                .map(callee ->
                                                                        node(caller) + " -> " + node(callee)))
                                                .toList()),
                                Report.Section.rows(
                                        "REFERENCES",
                                        functions.stream().flatMap(this::references).toList())));
        return report.write(out);
    }

    // --- [ROWS]

    private static String node(Function function) {
        return function.getEntryPoint() + " " + function.getName(true);
    }

    private Stream<String> references(Function function) {
        return CollectionUtils.asStream(
                        currentProgram.getReferenceManager().getReferencesTo(function.getEntryPoint()))
                .filter(reference -> !reference.getReferenceType().isCall())
                .map(Reference::getFromAddress)
                .map(from ->
                        "%s <- %s %s"
                                .formatted(
                                        node(function),
                                        from,
                                        Optional.ofNullable(getFunctionContaining(from))
                                                .map(Graph::node)
                                                .orElse("-")));
    }
}
