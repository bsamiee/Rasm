package rtti;

import module java.base;

import com.google.common.collect.ImmutableMap;
import com.google.common.collect.Maps;

import ghidra.app.util.bin.BinaryReader;
import ghidra.app.util.bin.MemoryByteProvider;
import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSet;
import ghidra.program.model.address.AddressSetView;
import ghidra.program.model.listing.Program;
import ghidra.program.model.mem.MemoryBlock;
import ghidra.program.model.symbol.Reference;
import ghidra.program.model.symbol.Symbol;

import headless.Fault;
import headless.Result;

import org.apache.commons.io.function.IOStream;

import util.CollectionUtils;

// --- [SERVICES] ------------------------------------------------------------------------

public final class Itanium {
    private static final Pattern TYPEINFO_SYMBOL = Pattern.compile("^_*ZTI");

    private final Program program;
    private final BinaryReader image;
    private final int pointer;
    private final AddressSetView code;

    private record Header(TypeInfo type, Address from) {}

    public Itanium(Program program) {
        this.program = program;
        this.image =
                new BinaryReader(
                        MemoryByteProvider.createDefaultAddressSpaceByteProvider(program, false),
                        !program.getMemory().isBigEndian());
        this.pointer = program.getDefaultPointerSize();
        this.code = program.getMemory().getExecuteSet();
    }

    // --- [READING]

    private <T> Result<T> decode(
            Address address, String subject, BinaryReader.ReaderFunction<T> parse) {
        return Result.<T>attempt(
                        () -> parse.get(image.clone(address.getOffset())),
                        IOException.class,
                        UncheckedIOException.class)
                .mapFaults(fault -> new Fault.AtAddress(address, subject, fault));
    }

    private Address target(BinaryReader reader) throws IOException {
        return program.getAddressFactory()
                .getDefaultAddressSpace()
                .getTruncatedAddress(reader.readNextValue(pointer) & Long.MAX_VALUE, true);
    }

    private Stream<Address> referrers(Address address) {
        return CollectionUtils.asStream(program.getReferenceManager().getReferencesTo(address))
                .map(Reference::getFromAddress)
                .filter(Address::isMemoryAddress);
    }

    // --- [TYPEINFO]

    public List<Result<TypeInfo>> typeinfos() {
        return Arrays.stream(TypeInfo.Kind.values())
                .flatMap(kind ->
                        CollectionUtils.asStream(
                                        program.getSymbolTable().getSymbolIterator("*__cxxabiv1*", true))
                                .filter(kind::names)
                                .flatMap(this::anchors)
                                .flatMap(this::referrers)
                                .filter(from -> !code.contains(from))
                                .distinct()
                                .map(from -> typeinfo(from, kind)))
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
                                case SI ->
                                        List.of(
                                                new TypeInfo.Base(
                                                        target(reader), 0, EnumSet.of(TypeInfo.Flag.PUBLIC)));
                                case VMI -> {
                                    reader.setPointerIndex(
                                            reader.getPointerIndex() + BinaryReader.SIZEOF_INT);
                                    long count = reader.readNextUnsignedInt();
                                    yield IOStream.adapt(Stream.generate(() -> reader).limit(count))
                                            .map(entry ->
                                                    TypeInfo.Base.decode(
                                                            target(entry), entry.readNextValue(pointer)))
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
        ImmutableMap<Address, TypeInfo> indexed = Maps.uniqueIndex(types, TypeInfo::address);
        return address ->
                Optional.ofNullable(indexed.get(address))
                        .map(TypeInfo::name)
                        .or(() ->
                                Optional.ofNullable(program.getSymbolTable().getPrimarySymbol(address))
                                        .map(Symbol::getName)
                                        .map(name -> TYPEINFO_SYMBOL.matcher(name).replaceFirst("")))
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
        List<Header> headers =
                types.stream()
                        .flatMap(type ->
                                referrers(type.address())
                                        .filter(from -> !occupied.contains(from))
                                        .map(from -> new Header(type, from)))
                        .toList();
        AddressSet ends =
                headers.stream()
                        .map(Header::from)
                        .collect(
                                () -> new AddressSet(occupied),
                                (set, from) -> set.add(from.subtract(pointer), from.add(pointer - 1L)),
                                AddressSet::add);
        return headers.stream().flatMap(header -> vtable(header, ends)).toList();
    }

    private Stream<Result<Vtable>> vtable(Header header, AddressSetView ends) {
        Address vtable = header.from().subtract(pointer);
        return switch (decode(vtable, "vtable", reader -> reader.readNextValue(pointer))) {
            case Result.Success(var offset) when offset > 0 -> Stream.empty();
            case Result.Success(var offset) ->
                    Stream.of(
                            slots(header.from(), ends)
                                    .map(rows -> new Vtable(vtable, header.type(), offset, rows)));
            case Result.Failure(var faults) -> Stream.of(new Result.Failure<>(faults));
        };
    }

    private Result<List<String>> slots(Address from, AddressSetView ends) {
        return Result.all(
                Stream.ofNullable(program.getMemory().getBlock(from))
                        .flatMap(block ->
                                Stream.iterate(
                                        from.add(pointer),
                                        at -> block.contains(at) && !ends.contains(at),
                                        at -> at.add(pointer)))
                        .map(at -> decode(at, "slot", this::target).map(this::slot))
                        .gather(
                                Gatherer.<Result<Optional<String>>, Result<String>>ofSequential(
                                        (_, slot, sink) ->
                                                switch (slot) {
                                                    case Result.Success(var found) when found.isPresent() ->
                                                            sink.push(new Result.Success<>(found.get()));
                                                    case Result.Success<Optional<String>> _ -> false;
                                                    case Result.Failure(var faults) -> {
                                                        sink.push(new Result.Failure<>(faults));
                                                        yield false;
                                                    }
                                                })));
    }

    private Optional<String> slot(Address target) {
        Optional<MemoryBlock> block = Optional.ofNullable(program.getMemory().getBlock(target));
        return Optional.ofNullable(program.getFunctionManager().getFunctionAt(target))
                .map(_ -> "function")
                .or(() -> block.filter(MemoryBlock::isExternalBlock).map(_ -> "import"))
                .or(() -> block.filter(MemoryBlock::isExecute).map(_ -> "code"))
                .map(kind ->
                        "%s %s %s"
                                .formatted(
                                        target,
                                        kind,
                                        Optional.ofNullable(program.getSymbolTable().getPrimarySymbol(target))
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
                                                        program.getFunctionManager().getFunctionContaining(from))
                                                .map(function -> function.getName(true))
                                                .orElse("-")));
    }
}
