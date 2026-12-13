import module java.base;

import com.google.common.collect.Maps;

import ghidra.app.services.Analyzer;
import ghidra.util.classfinder.ClassSearcher;

import headless.Fault;
import headless.Result;
import headless.Script;
import headless.Usage;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Analyzers extends Script {
    @Override
    protected String body() {
        var usage = new Usage(getScriptName(), "<analyzer>...");
        Set<String> known =
                ClassSearcher.getInstances(Analyzer.class).stream()
                        .map(Analyzer::getName)
                        .collect(Collectors.toUnmodifiableSet());
        List<String> names =
                usage.value(
                        Usage.nonEmpty(Arrays.stream(getScriptArgs()).distinct().toList(), "analyzer")
                                .flatMap(requested ->
                                        Result.all(
                                                requested.stream()
                                                        .map(name ->
                                                                Result.cond(
                                                                        known.contains(name),
                                                                        () -> name,
                                                                        () -> new Fault.Invalid(
                                                                                "Argument",
                                                                                name,
                                                                                "names no analyzer"))))));
        Map<Boolean, List<String>> registered =
                names.stream()
                        .collect(
                                Collectors.partitioningBy(
                                        getCurrentAnalysisOptionsAndValues(currentProgram)::containsKey));
        setAnalysisOptions(currentProgram, Maps.toMap(registered.get(true), _ -> "false"));
        return Stream.concat(
                        registered.get(true).stream().map(name -> name + " disabled"),
                        registered.get(false).stream()
                                .map(name -> name + " registers no option on " + currentProgram.getName()))
                .collect(Collectors.joining("\n"));
    }
}
