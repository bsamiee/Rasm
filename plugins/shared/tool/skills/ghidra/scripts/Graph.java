import module java.base;

import callgraph.Functions;

import ghidra.app.script.GhidraScript;
import ghidra.program.model.listing.Function;
import ghidra.program.model.symbol.Reference;

import headless.Report;
import headless.Usage;

import util.CollectionUtils;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Graph extends GhidraScript {

    private static String node(Function function) {
        return function.getEntryPoint() + " " + function.getName(true);
    }

    private Stream<String> calls(Function caller) {
        return Functions.callees(caller, monitor)
                .sorted(Functions.BY_ENTRY)
                .map(callee -> node(caller) + " -> " + node(callee));
    }

    private Stream<String> references(Function function) {
        return CollectionUtils.asStream(
                        currentProgram
                                .getReferenceManager()
                                .getReferencesTo(function.getEntryPoint()))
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

    @Override
    public void run() throws Exception {
        Path out = new Usage(getScriptName(), "<out>").only(getScriptArgs());
        List<Function> functions =
                Functions.internal(currentProgram).filter(Functions::isDecompilable).toList();
        var report =
                new Report(
                        currentProgram,
                        List.of(
                                Report.Section.rows(
                                        "CALLS", functions.stream().flatMap(this::calls).toList()),
                                Report.Section.rows(
                                        "REFERENCES",
                                        functions.stream().flatMap(this::references).toList())),
                        List.of());
        println(report.write(out));
    }
}
