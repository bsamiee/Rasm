import module java.base;

import annotation.Edits;
import annotation.Local;
import annotation.Outcome;
import annotation.Row;

import decompiler.Decompilation;

import ghidra.app.decompiler.DecompileResults;
import ghidra.app.script.GhidraScript;
import ghidra.program.model.listing.Function;

import headless.Report;
import headless.Result;
import headless.Usage;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Apply extends GhidraScript {
    private record Target(Row row, Function function) {}

    @Override
    public void run() throws Exception {
        var usage = new Usage(getScriptName(), Row.form());
        String[] args = getScriptArgs();
        Path out = usage.out(args);
        List<String> files = usage.operands(args);
        List<Row> rows =
                usage.values(
                        Stream.concat(
                                usage.<Row>require(!files.isEmpty(), "rows file"),
                                files.stream()
                                        .flatMap(file -> Row.read(Path.of(file), currentProgram))));
        var edits = new Edits(currentProgram, monitor);
        List<Outcome> named = rows.stream().map(edits::name).toList();
        List<Target> targets =
                rows.stream()
                        .filter(row -> row.kind() == Row.Kind.FUNCTION)
                        .flatMap(row ->
                                Stream.ofNullable(getFunctionAt(row.address()))
                                        .map(function -> new Target(row, function)))
                        .toList();
        List<Outcome> typed =
                targets.stream()
                        .flatMap(target -> edits.type(target.row(), target.function()))
                        .toList();
        List<Outcome> removed =
                targets.stream()
                        .flatMap(target -> edits.remove(target.row(), target.function()))
                        .toList();
        SequencedMap<Function, Result<DecompileResults>> decompiled =
                Decompilation.run(
                        currentProgram,
                        targets.stream()
                                .filter(target ->
                                        target.row()
                                                .locals(Local.Rename.class)
                                                .findAny()
                                                .isPresent())
                                .map(Target::function)
                                .distinct()
                                .toList(),
                        Map.of(),
                        results -> results,
                        monitor);
        List<Outcome> renamed =
                targets.stream()
                        .flatMap(target ->
                                Stream.ofNullable(decompiled.get(target.function()))
                                        .flatMap(result -> edits.rename(target.row(), result)))
                        .toList();
        Map<Outcome.Status, List<String>> outcomes =
                Stream.of(named, typed, removed, renamed)
                        .flatMap(List::stream)
                        .collect(
                                Collectors.groupingBy(
                                        Outcome::status,
                                        () -> new EnumMap<>(Outcome.Status.class),
                                        Collectors.mapping(
                                                Outcome::row, Collectors.toUnmodifiableList())));
        var report =
                new Report(
                        currentProgram,
                        Arrays.stream(Outcome.Status.values())
                                .map(status ->
                                        Report.Section.rows(
                                                status.name(),
                                                outcomes.getOrDefault(status, List.of())))
                                .toList(),
                        files);
        println(report.write(out));
    }
}
