import module java.base;

import com.google.common.collect.Maps;
import com.google.common.collect.Sets;

import ghidra.app.services.Analyzer;
import ghidra.util.classfinder.ClassSearcher;

import headless.Fault;
import headless.Result;
import headless.Script;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Analyzers extends Script {
    @Override
    protected String form() {
        return "<analyzer>...";
    }

    @Override
    protected String body() {
        Set<String> known =
                ClassSearcher.getInstances(Analyzer.class).stream()
                        .map(Analyzer::getName)
                        .collect(Collectors.toUnmodifiableSet());
        Stream<Result<String>> names =
                nonEmpty(List.of(getScriptArgs()), "analyzer").stream()
                        .map(name ->
                                Result.cond(
                                        known.contains(name),
                                        () -> name,
                                        new Fault.Invalid("Argument", name, "names no analyzer")));
        Set<String> requested = new LinkedHashSet<>(value(Result.all(names)));
        Set<String> registered = getCurrentAnalysisOptionsAndValues(currentProgram).keySet();
        Set<String> disabled = Sets.intersection(requested, registered);
        setAnalysisOptions(currentProgram, Maps.toMap(disabled, _ -> "false"));
        String absent = " registers no option on " + currentProgram.getName();
        return Stream.concat(
                        disabled.stream().map(name -> name + " disabled"),
                        Sets.difference(requested, registered).stream().map(name -> name + absent))
                .collect(Collectors.joining("\n"));
    }
}
