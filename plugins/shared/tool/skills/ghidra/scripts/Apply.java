import module java.base;

import annotation.Edits;
import annotation.Local;
import annotation.Row;

import com.google.common.collect.ImmutableMap;

import decompiler.Decompilation;
import decompiler.Limits;

import ghidra.program.model.listing.Function;
import ghidra.program.model.pcode.HighSymbol;

import headless.Outcome;
import headless.Report;
import headless.Result;
import headless.Script;
import headless.Usage;

import org.apache.commons.lang3.stream.Streams;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Apply extends Script {
    @Override
    protected String body() throws Exception {
        var usage = new Usage(getScriptName(), "report", Row.form());
        Usage.Operands operands = usage.split(getScriptArgs());
        List<Row> rows =
                usage.value(
                        Usage.nonEmpty(operands.rest(), "rows file")
                                .flatMap(files ->
                                        Result.all(
                                                files.stream()
                                                        .flatMap(file ->
                                                                Row.read(Path.of(file), currentProgram)))));
        var edits = new Edits(currentProgram);
        List<Outcome<Edits.Status>> named = rows.stream().flatMap(edits::name).toList();
        List<Row.Procedure> procedures = Streams.instancesOf(Row.Procedure.class, rows).toList();
        List<Outcome<Edits.Status>> typed = procedures.stream().flatMap(edits::type).toList();
        List<Outcome<Edits.Status>> removed = procedures.stream().flatMap(edits::remove).toList();
        List<Row.Procedure> renaming =
                procedures.stream()
                        .filter(row -> row.locals().stream().anyMatch(Local.Rename.class::isInstance))
                        .filter(row -> getFunctionAt(row.address()) != null)
                        .toList();
        Result<ImmutableMap<Function, Result<Map<String, HighSymbol>>>> decompiled =
                Decompilation.run(
                        currentProgram,
                        renaming.stream().map(row -> getFunctionAt(row.address())).distinct().toList(),
                        Limits.STORED,
                        results -> results.getHighFunction().getLocalSymbolMap().getNameToSymbolMap());
        List<Outcome<Edits.Status>> renamed =
                renaming.stream()
                        .flatMap(row ->
                                edits.rename(
                                        row,
                                        decompiled.flatMap(all -> all.get(getFunctionAt(row.address())))))
                        .toList();
        var report =
                new Report(
                        currentProgram,
                        Report.Section.byStatus(
                                Edits.Status.class,
                                Stream.of(named, typed, removed, renamed).flatMap(List::stream).toList()),
                        operands.rest());
        return report.write(operands.out());
    }
}
