import module java.base;

import callgraph.Functions;

import com.google.common.collect.ImmutableSetMultimap;

import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Function;
import ghidra.program.model.symbol.Reference;

import headless.ReportScript;

import util.CollectionUtils;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public class Graph extends ReportScript {

    // --- [REPORT]

    @Override
    protected List<Section> sections(List<String> operands) {
        none(operands);
        List<Function> functions =
                Functions.internal(currentProgram).filter(Functions::isDecompilable).toList();
        ImmutableSetMultimap<Function, Function> calls = Functions.calls(functions);
        List<String> edges =
                functions.stream()
                        .flatMap(caller ->
                                calls.get(caller).stream()
                                        .sorted(Functions.BY_ENTRY)
                                        .map(callee -> node(caller) + " -> " + node(callee)))
                        .toList();
        List<String> references = functions.stream().flatMap(this::references).toList();
        return List.of(new Section("CALLS", edges), new Section("REFERENCES", references));
    }

    // --- [ROWS]

    private static String node(Function function) {
        return function.getEntryPoint() + " " + function.getName(true);
    }

    private Stream<String> references(Function function) {
        return CollectionUtils.asStream(
                        currentProgram
                                .getReferenceManager()
                                .getReferencesTo(function.getEntryPoint()))
                .filter(reference -> !reference.getReferenceType().isCall())
                .map(Reference::getFromAddress)
                .map(from -> "%s <- %s %s".formatted(node(function), from, container(from)));
    }

    private String container(Address address) {
        return Optional.ofNullable(getFunctionContaining(address)).map(Graph::node).orElse("-");
    }
}
