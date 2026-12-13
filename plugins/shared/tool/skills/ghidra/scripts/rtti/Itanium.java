package rtti;

import module java.base;

import ghidra.app.util.bin.BinaryReader;
import ghidra.app.util.bin.MemoryByteProvider;
import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSet;
import ghidra.program.model.address.AddressSetView;
import ghidra.program.model.listing.Program;
import ghidra.program.model.mem.MemoryBlock;
import ghidra.program.model.symbol.Reference;
import ghidra.program.model.symbol.Symbol;

import headless.Result;

import org.apache.commons.io.function.IOStream;

import util.CollectionUtils;

// --- [SERVICES] ------------------------------------------------------------------------

public record Itanium(Program program, BinaryReader image, int pointer, AddressSetView code) {
    private static final Pattern TYPEINFO_SYMBOL = Pattern.compile("^_*ZTI");

    public static Itanium of(Program program) {
        return new Itanium(
                program,
                new BinaryReader(
                        MemoryByteProvider.createDefaultAddressSpaceByteProvider(program, false),
                        !program.getMemory().isBigEndian()),
                program.getDefaultPointerSize(),
                program.getMemory().getExecuteSet());
    }

    // --- [READING]

    private <T> Result<T> decode(
            Address address, String subject, BinaryReader.ReaderFunction<T> parse) {
        try {
            return new Result.Success<>(parse.get(image.clone(address.getOffset())));
        } catch (IOException exception) {
            return new Result.Failure<>(
                    "%s %s reads unmapped memory: %s"
                            .formatted(address, subject, Result.cause(exception)));
        }
    }

    private Address target(BinaryReader reader) throws IOException {
        return program.getAddressFactory()
                .getDefaultAddressSpace()
                .getTruncatedAddress(reader.readNextValue(pointer) & Long.MAX_VALUE, true);
    }

    public Stream<Address> referrers(Address address) {
        return CollectionUtils.asStream(program.getReferenceManager().getReferencesTo(address))
                .map(Reference::getFromAddress)
                .filter(Address::isMemoryAddress);
    }

    // --- [TYPEINFO]

    public List<Result<TypeInfo>> typeinfos() {
        return CollectionUtils.asStream(
                        program.getSymbolTable().getSymbolIterator("*__cxxabiv1*", true))
                .flatMap(symbol ->
                        TypeInfo.Kind.of(symbol).stream()
                                .flatMap(kind ->
                                        anchors(symbol)
                                                .flatMap(this::referrers)
                                                .filter(from -> !code.contains(from))
                                                .distinct()
                                                .map(from -> typeinfo(from, kind))))
                .toList();
    }

    private Stream<Address> anchors(Symbol symbol) {
        Address vtable = symbol.getAddress();
        return vtable.isMemoryAddress()
                ? Stream.of(vtable, vtable.add(2L * pointer))
                : Stream.of(vtable);
    }

    private Result<TypeInfo> typeinfo(Address address, TypeInfo.Kind kind) {
        return decode(
                address,
                kind.label(),
                reader -> {
                    reader.setPointerIndex(address.getOffset() + pointer);
                    String name = reader.readAsciiString(target(reader).getOffset());
                    List<TypeInfo.Base> bases =
                            switch (kind) {
                                case CLASS -> List.of();
                                case SI -> List.of(new TypeInfo.Base(target(reader), 2));
                                case VMI -> {
                                    reader.setPointerIndex(
                                            reader.getPointerIndex() + BinaryReader.SIZEOF_INT);
                                    yield IOStream.iterate(reader, _ -> reader)
                                            .limit(reader.readNextUnsignedInt())
                                            .map(entry ->
                                                    new TypeInfo.Base(
                                                            target(entry),
                                                            entry.readNextValue(pointer)))
                                            .unwrap()
                                            .toList();
                                }
                            };
                    return new TypeInfo(
                            address,
                            address.getNewAddress(reader.getPointerIndex() - 1),
                            kind,
                            name,
                            bases);
                });
    }

    public Function<Address, String> names(List<TypeInfo> types) {
        Map<Address, String> named =
                types.stream()
                        .collect(
                                Collectors.toMap(
                                        TypeInfo::address, TypeInfo::name, (first, _) -> first));
        return address ->
                Optional.ofNullable(named.get(address))
                        .or(() ->
                                Optional.ofNullable(
                                                program.getSymbolTable().getPrimarySymbol(address))
                                        .map(Symbol::getName)
                                        .map(name ->
                                                TYPEINFO_SYMBOL.matcher(name).replaceFirst("")))
                        .orElseGet(address::toString);
    }

    // --- [VTABLES]

    public List<Result<Vtable>> vtables(List<TypeInfo> types) {
        AddressSet occupied =
                types.stream()
                        .collect(
                                () -> new AddressSet(code),
                                (set, type) -> set.add(type.address(), type.end()),
                                AddressSet::add);
        List<Map.Entry<TypeInfo, Address>> headers =
                types.stream()
                        .flatMap(type ->
                                referrers(type.address())
                                        .filter(from -> !occupied.contains(from))
                                        .map(from -> Map.entry(type, from)))
                        .toList();
        AddressSet ends =
                headers.stream()
                        .map(Map.Entry::getValue)
                        .collect(
                                () -> new AddressSet(occupied),
                                (set, from) ->
                                        set.add(from.subtract(pointer), from.add(pointer - 1L)),
                                AddressSet::add);
        return headers.stream()
                .flatMap(header -> vtable(header.getKey(), header.getValue(), ends))
                .toList();
    }

    private Stream<Result<Vtable>> vtable(TypeInfo type, Address from, AddressSetView ends) {
        Address vtable = from.subtract(pointer);
        MemoryBlock block = program.getMemory().getBlock(from);
        Stream<Result<String>> slots =
                Stream.iterate(
                                from.add(pointer),
                                at -> block.contains(at) && !ends.contains(at),
                                at -> at.add(pointer))
                        .map(at -> decode(at, "slot", this::target).map(this::slot))
                        .takeWhile(slot -> slot.values().allMatch(Optional::isPresent))
                        .map(slot -> slot.map(Optional::orElseThrow));
        return Stream.of(decode(vtable, "vtable", reader -> reader.readNextValue(pointer)))
                .filter(top -> top.values().allMatch(offset -> offset <= 0))
                .map(top ->
                        top.flatMap(offset ->
                                Result.all(slots)
                                        .map(rows -> new Vtable(vtable, type, offset, rows))));
    }

    private Optional<String> slot(Address target) {
        var block = Optional.ofNullable(program.getMemory().getBlock(target));
        return Optional.ofNullable(program.getFunctionManager().getFunctionAt(target))
                .map(_ -> "function")
                .or(() -> block.filter(MemoryBlock::isExternalBlock).map(_ -> "import"))
                .or(() -> block.filter(MemoryBlock::isExecute).map(_ -> "code"))
                .map(kind ->
                        "%s %s %s"
                                .formatted(
                                        target,
                                        kind,
                                        Optional.ofNullable(
                                                        program.getSymbolTable()
                                                                .getPrimarySymbol(target))
                                                .map(symbol -> symbol.getName(true))
                                                .orElse("-")));
    }

    // --- [USERS]

    public Stream<String> users(Vtable vtable) {
        return referrers(vtable.address().add(2L * pointer))
                .sorted()
                .map(from ->
                        "%s %s %s"
                                .formatted(
                                        vtable.address(),
                                        from,
                                        Optional.ofNullable(
                                                        program.getFunctionManager()
                                                                .getFunctionContaining(from))
                                                .map(function -> function.getName(true))
                                                .orElse("-")));
    }
}
