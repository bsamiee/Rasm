import module java.base;

import ghidra.app.script.GhidraScript;
import ghidra.program.model.address.Address;

import headless.Report;
import headless.Result;
import headless.Usage;

import rtti.Itanium;
import rtti.TypeInfo;
import rtti.Vtable;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Rtti extends GhidraScript {
    @Override
    public void run() throws Exception {
        Path out = new Usage(getScriptName(), "<out>").only(getScriptArgs());
        var abi = Itanium.of(currentProgram);
        List<Result<TypeInfo>> parsed = abi.typeinfos();
        List<TypeInfo> types =
                parsed.stream()
                        .flatMap(Result::values)
                        .sorted(Comparator.comparing(TypeInfo::address))
                        .toList();
        List<Result<Vtable>> read = abi.vtables(types);
        List<Vtable> vtables =
                read.stream()
                        .flatMap(Result::values)
                        .sorted(Comparator.comparing(Vtable::address))
                        .toList();
        Function<Address, String> names = abi.names(types);
        var report =
                new Report(
                        currentProgram,
                        List.of(
                                Report.Section.rows(
                                        "TYPEINFO",
                                        types.stream().map(type -> type.row(names)).toList()),
                                Report.Section.rows(
                                        "VTABLES", vtables.stream().map(Vtable::row).toList()),
                                Report.Section.rows(
                                        "SLOTS",
                                        vtables.stream().flatMap(Vtable::slotRows).toList()),
                                Report.Section.rows(
                                        "USERS", vtables.stream().flatMap(abi::users).toList()),
                                Report.Section.rows(
                                        "FAILED",
                                        Stream.concat(
                                                        parsed.stream().flatMap(Result::failures),
                                                        read.stream().flatMap(Result::failures))
                                                .toList())),
                        List.of());
        println(report.write(out));
    }
}
