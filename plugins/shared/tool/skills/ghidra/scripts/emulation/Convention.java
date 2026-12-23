package emulation;

import module java.base;

import ghidra.program.model.data.DataType;
import ghidra.program.model.lang.CompilerSpec;
import ghidra.program.model.lang.PrototypeModel;
import ghidra.program.model.lang.Register;
import ghidra.program.model.listing.Program;
import ghidra.program.model.pcode.PcodeOp;
import ghidra.program.model.pcode.Varnode;

import headless.Fault;
import headless.Result;

import util.CollectionUtils;

// --- [TYPES] ---------------------------------------------------------------------------

public record Convention(
        String target, int size, int pushed, String stack, int pop, Register result) {

    // --- [CONSTRUCTION]

    public static Result<Convention> of(Program program) {
        CompilerSpec spec = program.getCompilerSpec();
        PrototypeModel model = spec.getDefaultCallingConvention();
        DataType[] returned = {program.getDataTypeManager().getPointer(null)};
        var result =
                Result.ofNullable(
                        model.getStorageLocations(program, returned, false, false)[0].getRegister(),
                        refusal(program, "returns pointers in no register"));
        var link =
                Result.of(
                        CollectionUtils.asStream(program.getListing().getInstructions(true))
                                .filter(instruction -> instruction.getFlowType().isCall())
                                .flatMap(instruction ->
                                        Arrays.stream(instruction.getPcode())
                                                .gather(Gatherers.windowSliding(2)))
                                .filter(pair -> pair.getLast().getOpcode() == PcodeOp.CALL)
                                .map(List::getFirst)
                                .filter(op ->
                                        op.getOpcode() == PcodeOp.STORE
                                                || (op.isAssignment()
                                                        && op.getOutput().isRegister()))
                                .findFirst(),
                        refusal(program, "holds no call storing its return address"));
        return link.zip(result, (op, register) -> of(program, spec, model, op, register));
    }

    private static Convention of(
            Program program,
            CompilerSpec spec,
            PrototypeModel model,
            PcodeOp link,
            Register result) {
        String stack = spec.getStackPointer().getName();
        boolean pushes = link.getOpcode() == PcodeOp.STORE;
        Varnode address = pushes ? link.getInput(2) : link.getOutput();
        int size = address.getSize();
        return new Convention(
                pushes
                        ? "*[%s]:%s %s".formatted(spec.getStackBaseSpace().getName(), size, stack)
                        : program.getRegister(address).getName(),
                size,
                pushes ? size : 0,
                stack,
                model.getExtrapop() == PrototypeModel.UNKNOWN_EXTRAPOP
                        ? model.getStackshift()
                        : model.getExtrapop(),
                result);
    }

    private static Fault refusal(Program program, String reason) {
        return new Fault.Invalid("Program", program.getName(), reason);
    }

    // --- [SLEIGH]

    public String stub(Optional<String> effect) {
        String body = effect.orElseGet(() -> result.getName() + " = 0;");
        return "%s\nlocal target:%s = %s;\n%s = %s + %s;\nreturn [target];"
                .formatted(body, size, target, stack, stack, pop);
    }

    public String enter(Layout layout) {
        long top = layout.top().getOffset() - pushed;
        return "%s = 0x%s;\n%s = 0x%s;"
                .formatted(
                        stack,
                        Long.toHexString(top),
                        target,
                        Long.toHexString(layout.sentinel().getOffset()));
    }
}
