import module java.base;

import ghidra.program.model.address.Address;

import headless.Report;
import headless.Result;
import headless.Script;
import headless.Usage;

import rtti.Itanium;
import rtti.TypeInfo;
import rtti.Vtable;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Rtti extends Script {
    @Override
    protected String body() throws IOException {
        Path out = new Usage(getScriptName(), "out", "").only(getScriptArgs());
        var abi = new Itanium(currentProgram);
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
                                        "TYPEINFO", types.stream().map(type -> type.row(names)).toList()),
                                Report.Section.rows("VTABLES", vtables.stream().map(Vtable::row).toList()),
                                Report.Section.rows(
                                        "SLOTS", vtables.stream().flatMap(Vtable::rows).toList()),
                                Report.Section.rows(
                                        "USERS", vtables.stream().flatMap(abi::users).toList()),
                                Report.Section.faults(
                                        "FAILED",
                                        Stream.concat(
                                                parsed.stream().flatMap(Result::faults),
                                                read.stream().flatMap(Result::faults)))));
        return report.write(out);
    }
}
