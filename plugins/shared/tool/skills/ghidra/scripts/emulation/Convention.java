package emulation;

import module java.base;

import ghidra.program.model.data.DataType;
import ghidra.program.model.lang.CompilerSpec;
import ghidra.program.model.lang.PrototypeModel;
import ghidra.program.model.lang.Register;
import ghidra.program.model.listing.Program;
import ghidra.program.model.pcode.PcodeOp;

import headless.Result;

import util.CollectionUtils;

// --- [MODELS] --------------------------------------------------------------------------

public record Convention(
        String target, int size, int push, String stack, int pop, Register result) {

    // --- [DERIVATION]

    public static Result<Convention> of(Program program) {
        CompilerSpec spec = program.getCompilerSpec();
        PrototypeModel model = spec.getDefaultCallingConvention();
        String stack = spec.getStackPointer().getName();
        int pop =
                model.getExtrapop() == PrototypeModel.UNKNOWN_EXTRAPOP
                        ? model.getStackshift()
                        : model.getExtrapop();
        Register result =
                model
                        .getStorageLocations(
                                program,
                                new DataType[] {program.getDataTypeManager().getPointer(null)},
                                false,
                                false)[0]
                        .getRegister();
        return CollectionUtils.asStream(program.getListing().getInstructions(true))
                .filter(instruction -> instruction.getFlowType().isCall())
                .flatMap(instruction ->
                        Arrays.stream(instruction.getPcode())
                                .gather(Gatherers.windowSliding(2))
                                .filter(pair -> pair.getLast().getOpcode() == PcodeOp.CALL)
                                .map(List::getFirst)
                                .filter(op ->
                                        op.getOpcode() == PcodeOp.STORE
                                                || op.getOutput() != null
                                                        && op.getOutput().isRegister()))
                .findFirst()
                .<Result<Convention>>map(op ->
                        op.getOpcode() == PcodeOp.STORE
                                ? new Result.Success<>(
                                        new Convention(
                                                "*[%s]:%s %s"
                                                        .formatted(
                                                                spec.getStackBaseSpace().getName(),
                                                                op.getInput(2).getSize(),
                                                                stack),
                                                op.getInput(2).getSize(),
                                                op.getInput(2).getSize(),
                                                stack,
                                                pop,
                                                result))
                                : new Result.Success<>(
                                        new Convention(
                                                program.getRegister(op.getOutput()).getName(),
                                                op.getOutput().getSize(),
                                                0,
                                                stack,
                                                pop,
                                                result)))
                .orElseGet(() ->
                        new Result.Failure<>(
                                "Program `%s` holds no call storing its return address"
                                        .formatted(program.getName())));
    }

    // --- [SLEIGH]

    public String stub(String effect) {
        return "%s\nlocal target:%s = %s;\n%s = %s + %s;\nreturn [target];"
                .formatted(effect, size, target, stack, stack, pop);
    }

    public String fallback() {
        return result.getName() + " = 0;";
    }

    public String enter(Layout layout) {
        return String.format(
                Locale.ROOT,
                "%s = 0x%x;\n%s = 0x%x;",
                stack,
                layout.top().getOffset() - push,
                target,
                layout.sentinel().getOffset());
    }
}
