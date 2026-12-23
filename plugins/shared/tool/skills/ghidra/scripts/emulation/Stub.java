package emulation;

import module java.base;

import callgraph.Functions;

import com.google.common.collect.ImmutableMap;
import com.google.common.collect.Sets;
import com.google.common.collect.Streams;

import ghidra.app.plugin.processors.sleigh.SleighException;
import ghidra.app.plugin.processors.sleigh.SleighLanguage;
import ghidra.pcode.exec.PcodeProgram;
import ghidra.pcode.exec.PcodeUseropLibrary;
import ghidra.pcode.exec.SleighProgramCompiler;
import ghidra.program.model.address.Address;
import ghidra.program.model.listing.Data;
import ghidra.program.model.listing.Function;
import ghidra.program.model.listing.Program;
import ghidra.program.model.symbol.Reference;

import headless.Fault;
import headless.Result;

import util.CollectionUtils;

// --- [TYPES] ---------------------------------------------------------------------------

public record Stub(
        Address address,
        String name,
        Stub.Origin origin,
        PcodeProgram effect,
        List<Address> slots) {

    // --- [FIELDS]

    private static final long STRIDE = 0x10L;

    // --- [ORIGINS]

    public enum Origin {
        REQUESTED,
        FALLBACK
    }

    // --- [CONSTRUCTION]

    private record Site(Address address, String name, List<Address> slots) {}

    private record Pointed(Function external, List<Address> slots) {}

    public static Result<List<Stub>> of(
            Program program, Layout layout, Convention convention, Map<String, String> effects) {
        Stream<Site> thunks =
                Functions.internal(program)
                        .filter(Function::isThunk)
                        .filter(thunk -> Functions.thunked(thunk).isExternal())
                        .map(thunk -> site(thunk.getEntryPoint(), thunk, List.of()));
        Stream<Pointed> pointed =
                CollectionUtils.asStream(program.getFunctionManager().getExternalFunctions())
                        .map(external -> new Pointed(external, slots(external)))
                        .filter(each -> !each.slots().isEmpty());
        Stream<Site> traps =
                Streams.mapWithIndex(
                        pointed,
                        (each, index) ->
                                site(
                                        layout.traps().add(index * STRIDE),
                                        each.external(),
                                        each.slots()));
        List<Site> sites = Stream.concat(thunks, traps).toList();
        Set<String> names = sites.stream().map(Site::name).collect(Collectors.toSet());
        Stream<Result<Map.Entry<String, PcodeProgram>>> unknown =
                Sets.difference(effects.keySet(), names).stream()
                        .map(name ->
                                new Result.Failure<>(
                                        new Fault.Invalid(
                                                "Stub", name, "names no external function")));
        Stream<Result<Map.Entry<String, PcodeProgram>>> compiled =
                names.stream().map(name -> compile(program, convention, name, effects.get(name)));
        return Result.all(Stream.concat(unknown, compiled))
                .map(ImmutableMap::copyOf)
                .map(programs ->
                        sites.stream()
                                .map(site ->
                                        new Stub(
                                                site.address(),
                                                site.name(),
                                                effects.get(site.name()) == null
                                                        ? Origin.FALLBACK
                                                        : Origin.REQUESTED,
                                                programs.get(site.name()),
                                                site.slots()))
                                .toList());
    }

    private static Result<Map.Entry<String, PcodeProgram>> compile(
            Program program, Convention convention, String name, String effect) {
        return Result.attempt(
                        () ->
                                SleighProgramCompiler.compileProgram(
                                        (SleighLanguage) program.getLanguage(),
                                        "stub:" + name,
                                        convention.stub(Optional.ofNullable(effect)),
                                        PcodeUseropLibrary.nil()),
                        SleighException.class)
                .map(sleigh -> Map.entry(name, sleigh))
                .mapFaults(fault -> new Fault.Within("Stub", name, fault));
    }

    private static Site site(Address address, Function function, List<Address> slots) {
        return new Site(address, Functions.thunked(function).getName(), slots);
    }

    private static List<Address> slots(Function external) {
        Program program = external.getProgram();
        return CollectionUtils.asStream(
                        program.getReferenceManager().getReferencesTo(external.getEntryPoint()))
                .map(Reference::getFromAddress)
                .map(program.getListing()::getDataAt)
                .filter(Objects::nonNull)
                .filter(Data::isPointer)
                .map(Data::getAddress)
                .toList();
    }

    // --- [ROWS]

    public String row() {
        return Stream.concat(
                        Stream.of(address.toString(), name, origin.name().toLowerCase(Locale.ROOT)),
                        slots.stream().map(slot -> "slot=" + slot))
                .collect(Collectors.joining(" "));
    }
}
