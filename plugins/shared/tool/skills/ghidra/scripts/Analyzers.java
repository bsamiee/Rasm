import module java.base;

import ghidra.app.script.GhidraScript;
import ghidra.app.services.Analyzer;
import ghidra.util.classfinder.ClassSearcher;

import headless.Usage;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Analyzers extends GhidraScript {
    @Override
    public void run() {
        var usage = new Usage(getScriptName(), "<analyzer>...");
        List<String> names = Arrays.stream(getScriptArgs()).distinct().toList();
        Set<String> analyzers =
                ClassSearcher.getInstances(Analyzer.class).stream()
                        .map(Analyzer::getName)
                        .collect(Collectors.toUnmodifiableSet());
        usage.reject(
                Stream.concat(
                        Stream.of("Arguments name no analyzer").filter(_ -> names.isEmpty()),
                        names.stream()
                                .filter(Predicate.not(analyzers::contains))
                                .map("Argument `%s` names no analyzer"::formatted)));
        Map<Boolean, List<String>> registered =
                names.stream()
                        .collect(
                                Collectors.partitioningBy(
                                        getCurrentAnalysisOptionsAndValues(currentProgram).keySet()
                                                ::contains));
        setAnalysisOptions(
                currentProgram,
                registered.get(true).stream()
                        .collect(Collectors.toMap(name -> name, _ -> "false")));
        registered.get(true).forEach(name -> println(name + " disabled"));
        registered
                .get(false)
                .forEach(name ->
                        println(name + " registers no option on " + currentProgram.getName()));
    }
}
