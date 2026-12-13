import module java.base;

import ghidra.program.model.address.Address;

import headless.ReportScript;
import headless.Result;

import rtti.Itanium;
import rtti.TypeInfo;
import rtti.Vtable;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Rtti extends ReportScript {
    @Override
    protected List<Section> sections(List<String> operands) {
        none(operands);
        var abi = new Itanium(currentProgram);
        Result.Parts<TypeInfo> types = abi.typeinfos();
        Result.Parts<Vtable> vtables = abi.vtables(types.values());
        Function<Address, String> names = abi.names(types.values());
        return List.of(
                new Section(
                        "TYPEINFO", types.values().stream().map(type -> type.row(names)).toList()),
                new Section("VTABLES", vtables.values().stream().map(Vtable::row).toList()),
                new Section("SLOTS", vtables.values().stream().flatMap(Vtable::rows).toList()),
                new Section("USERS", vtables.values().stream().flatMap(abi::users).toList()),
                Section.faults("FAILED", types.faults(), vtables.faults()));
    }
}
