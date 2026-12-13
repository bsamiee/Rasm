import module java.base;

import annotation.Edits;
import annotation.Row;

import com.google.common.collect.ImmutableListMultimap;
import com.google.common.collect.Maps;

import decompiler.Decompilation;

import ghidra.program.model.listing.Function;
import ghidra.program.model.pcode.LocalSymbolMap;

import headless.ReportScript;
import headless.Result;

import org.apache.commons.lang3.stream.Streams;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Apply extends ReportScript {
    private record Target(Function function, Row.Procedure row) {}

    @Override
    protected String form() {
        return "<out> " + Row.form();
    }

    @Override
    protected List<Section> sections(List<String> operands) throws Exception {
        Stream<Result<List<Row>>> files =
                nonEmpty(operands, "rows file").stream()
                        .map(file -> Row.read(Path.of(file), currentProgram));
        List<Row> rows = value(Result.all(files)).stream().flatMap(List::stream).toList();
        var edits = new Edits(currentProgram);
        Result.Parts<Outcome<Edits.Status>> named =
                Result.partition(rows.stream().map(edits::name));
        List<Target> targets =
                Streams.instancesOf(Row.Procedure.class, rows)
                        .flatMap(row ->
                                Stream.ofNullable(getFunctionAt(row.address()))
                                        .map(function -> new Target(function, row)))
                        .toList();
        Result.Parts<Outcome<Edits.Status>> typed =
                Result.partition(
                        targets.stream()
                                .flatMap(target -> edits.type(target.function(), target.row())));
        ImmutableListMultimap<Function, Row.Rename> renames =
                targets.stream()
                        .collect(
                                ImmutableListMultimap.flatteningToImmutableListMultimap(
                                        Target::function,
                                        target -> target.row().locals(Row.Rename.class)));
        Result.Parts<LocalSymbolMap> decompiled =
                Decompilation.run(
                        currentProgram,
                        Maps.toMap(renames.keySet(), _ -> "renamed"),
                        Decompilation.Limits.STORED,
                        results -> results.getHighFunction().getLocalSymbolMap());
        Result.Parts<Outcome<Edits.Status>> renamed =
                Result.partition(
                        decompiled.values().stream()
                                .flatMap(symbols ->
                                        renames
                                                .get(symbols.getHighFunction().getFunction())
                                                .stream()
                                                .map(rename -> edits.rename(symbols, rename))));
        List<Outcome<Edits.Status>> edited =
                Stream.of(named, typed, renamed).flatMap(stage -> stage.values().stream()).toList();
        Section rejected =
                Section.faults(
                        "REJECTED",
                        named.faults(),
                        typed.faults(),
                        decompiled.faults(),
                        renamed.faults());
        return Stream.concat(Section.byStatus(Edits.Status.class, edited), Stream.of(rejected))
                .toList();
    }
}
