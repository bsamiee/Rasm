package emulation;

import module java.base;

import ghidra.program.model.address.AddressSpace;
import ghidra.program.model.data.DataType;
import ghidra.program.model.lang.CompilerSpec;
import ghidra.program.model.lang.PrototypeModel;
import ghidra.program.model.lang.Register;
import ghidra.program.model.listing.Program;
import ghidra.program.model.pcode.PcodeOp;

import headless.Fault;
import headless.Result;

import util.CollectionUtils;

// --- [MODELS] --------------------------------------------------------------------------

public record Convention(Convention.ReturnSlot slot, String stack, int pop, Register result) {
    public sealed interface ReturnSlot {
        record InRegister(Register register) implements ReturnSlot {}

        record OnStack(AddressSpace space, int size) implements ReturnSlot {}
    }

    // --- [DERIVATION]

    public static Result<Convention> of(Program program) {
        CompilerSpec spec = program.getCompilerSpec();
        PrototypeModel model = spec.getDefaultCallingConvention();
        Register result =
                model.getStorageLocations(
                                program,
                                new DataType[] {program.getDataTypeManager().getPointer(null)},
                                false,
                                false)[0]
                        .getRegister();
        return Result.of(
                        CollectionUtils.asStream(program.getListing().getInstructions(true))
                                .filter(instruction -> instruction.getFlowType().isCall())
                                .flatMap(instruction ->
                                        Arrays.stream(instruction.getPcode())
                                                .gather(Gatherers.windowSliding(2))
                                                .filter(pair -> pair.getLast().getOpcode() == PcodeOp.CALL)
                                                .map(List::getFirst))
                                .<ReturnSlot>mapMulti((op, slots) -> {
                                    if (op.getOpcode() == PcodeOp.STORE) {
                                        slots.accept(
                                                new ReturnSlot.OnStack(
                                                        spec.getStackBaseSpace(), op.getInput(2).getSize()));
                                    } else if (op.getOutput() != null && op.getOutput().isRegister()) {
                                        slots.accept(
                                                new ReturnSlot.InRegister(program.getRegister(op.getOutput())));
                                    }
                                })
                                .findFirst(),
                        () -> new Fault.Invalid(
                                "Program", program.getName(), "holds no call storing its return address"))
                .map(slot ->
                        new Convention(
                                slot,
                                spec.getStackPointer().getName(),
                                model.getExtrapop() == PrototypeModel.UNKNOWN_EXTRAPOP
                                        ? model.getStackshift()
                                        : model.getExtrapop(),
                                result));
    }

    // --- [SLOT]

    String target() {
        return switch (slot) {
            case ReturnSlot.InRegister(var register) -> register.getName();
            case ReturnSlot.OnStack(var space, var size) ->
                    "*[%s]:%s %s".formatted(space.getName(), size, stack);
        };
    }

    private int size() {
        return switch (slot) {
            case ReturnSlot.InRegister(var register) -> register.getMinimumByteSize();
            case ReturnSlot.OnStack(var _, var size) -> size;
        };
    }

    private int push() {
        return switch (slot) {
            case ReturnSlot.InRegister _ -> 0;
            case ReturnSlot.OnStack(var _, var size) -> size;
        };
    }

    // --- [SLEIGH]

    public String stub(Optional<String> effect) {
        return "%s\nlocal target:%s = %s;\n%s = %s + %s;\nreturn [target];"
                .formatted(
                        effect.orElseGet(() -> result.getName() + " = 0;"),
                        size(),
                        target(),
                        stack,
                        stack,
                        pop);
    }

    public String enter(Layout layout) {
        return "%s = %#x;\n%s = %#x;"
                .formatted(
                        stack,
                        layout.top().getOffset() - push(),
                        target(),
                        layout.sentinel().getOffset());
    }
}
