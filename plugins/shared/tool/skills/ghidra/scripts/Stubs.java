import module java.base;

import com.google.common.collect.ImmutableListMultimap;

import ghidra.app.script.GhidraScript;
import ghidra.app.util.bin.format.objc.objc1.Objc1Constants;
import ghidra.app.util.sourcelanguage.ObjcSourceLanguageSpecExtension;
import ghidra.program.model.data.PointerDataType;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Function.FunctionUpdateType;
import ghidra.program.model.listing.ParameterImpl;
import ghidra.program.model.listing.ReturnParameterImpl;
import ghidra.program.model.symbol.SourceType;
import ghidra.util.exception.DuplicateNameException;
import ghidra.util.exception.InvalidInputException;

import headless.Arguments;
import headless.Functions;
import headless.Report;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Stubs extends GhidraScript {

    // --- [RENAMES]

    enum Status {
        RENAMED,
        UNCHANGED,
        UNRESOLVED,
        REJECTED
    }

    private Map.Entry<Status, String> rename(Function stub, String selector) {
        String name = Objc1Constants.OBJC_MSG_SEND + "$" + selector;
        String row = stub.getEntryPoint() + " " + stub.getName(true);
        if (name.equals(stub.getName())
                && Objects.equals(
                        stub.getCallingConventionName(),
                        ObjcSourceLanguageSpecExtension.OBJC_MSGSEND_STUBS)) {
            return Map.entry(Status.UNCHANGED, row);
        }
        try {
            stub.updateFunction(
                    ObjcSourceLanguageSpecExtension.OBJC_MSGSEND_STUBS,
                    new ReturnParameterImpl(PointerDataType.dataType, currentProgram),
                    List.of(new ParameterImpl("self", PointerDataType.dataType, currentProgram)),
                    FunctionUpdateType.DYNAMIC_STORAGE_ALL_PARAMS,
                    true,
                    SourceType.ANALYSIS);
            stub.setVarArgs(true);
            stub.setName(name, SourceType.ANALYSIS);
            return Map.entry(Status.RENAMED, row + " -> " + stub.getName(true));
        } catch (DuplicateNameException | InvalidInputException exception) {
            return Map.entry(
                    Status.REJECTED,
                    row
                            + ": "
                            + Objects.requireNonNullElseGet(
                                    exception.getMessage(), exception::toString));
        }
    }

    // --- [EXECUTION]

    @Override
    public void run() throws Exception {
        Path out = new Arguments.Usage(getScriptName(), "<out>").only(getScriptArgs());
        ImmutableListMultimap<Status, String> outcomes =
                Functions.internal(currentProgram)
                        .filter(Functions::isStub)
                        .map(stub ->
                                Functions.selector(stub)
                                        .map(selector -> rename(stub, selector))
                                        .orElseGet(() ->
                                                Map.entry(
                                                        Status.UNRESOLVED,
                                                        stub.getEntryPoint()
                                                                + " "
                                                                + stub.getName(true))))
                        .collect(
                                ImmutableListMultimap.toImmutableListMultimap(
                                        Map.Entry::getKey, Map.Entry::getValue));
        List<Report.Section> sections =
                Arrays.stream(Status.values())
                        .map(status -> Report.Section.rows(status.name(), outcomes.get(status)))
                        .toList();
        println(Report.write(out, currentProgram, sections, List.of()));
    }
}
