package rtti;

import module java.base;

import com.google.common.collect.ImmutableMap;
import com.google.common.collect.Maps;
import com.google.common.collect.Streams;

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
    private final Program program;
    private final BinaryReader image;
    private final int pointer;
    private final AddressSetView code;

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
                        () -> parse.get(image.clone(address.getOffset())), IOException.class)
                .mapFaults(fault -> new Fault.AtAddress(address, subject, fault));
    }

    private Address address(long offset) {
        return program.getAddressFactory()
                .getDefaultAddressSpace()
                .getTruncatedAddress(offset, true);
    }

    private Stream<Address> referrers(Address address) {
        return CollectionUtils.asStream(program.getReferenceManager().getReferencesTo(address))
                .map(Reference::getFromAddress)
                .filter(Address::isMemoryAddress);
    }

    private Optional<Symbol> symbol(Address address) {
        return Optional.ofNullable(program.getSymbolTable().getPrimarySymbol(address));
    }

    // --- [TYPEINFO]

    private static final Pattern TYPEINFO_SYMBOL = Pattern.compile("^_*ZTI");
    private static final long NON_UNIQUE = Long.MIN_VALUE;

    private record Candidate(Address address, TypeInfo.Kind kind) {}

    public Result.Parts<TypeInfo> typeinfos() {
        return Result.partition(
                Arrays.stream(TypeInfo.Kind.values())
                        .flatMap(this::candidates)
                        .distinct()
                        .sorted(Comparator.comparing(Candidate::address))
                        .map(this::typeinfo));
    }

    private Stream<Candidate> candidates(TypeInfo.Kind kind) {
        return CollectionUtils.asStream(
                        program.getSymbolTable().getSymbolIterator("*__cxxabiv1*", true))
                .filter(kind::names)
                .map(Symbol::getAddress)
                .flatMap(vtable ->
                        vtable.isMemoryAddress()
                                ? Stream.of(vtable, vtable.add(2L * pointer))
                                : Stream.of(vtable))
                .flatMap(this::referrers)
                .filter(from -> !code.contains(from))
                .map(from -> new Candidate(from, kind));
    }

    private Result<TypeInfo> typeinfo(Candidate candidate) {
        return decode(
                candidate.address(),
                candidate.kind().label(),
                reader -> typeinfo(candidate, reader));
    }

    private TypeInfo typeinfo(Candidate candidate, BinaryReader reader) throws IOException {
        Address address = candidate.address();
        reader.setPointerIndex(address.getOffset() + pointer);
        Address text = address(reader.readNextValue(pointer) & ~NON_UNIQUE);
        String name = reader.readAsciiString(text.getOffset());
        List<TypeInfo.Base> bases =
                switch (candidate.kind()) {
                    case CLASS -> List.of();
                    case SI ->
                            List.of(TypeInfo.Base.single(address(reader.readNextValue(pointer))));
                    case VMI -> bases(reader);
                };
        Address end = address.getNewAddress(reader.getPointerIndex() - 1);
        return new TypeInfo(address, end, candidate.kind(), name, bases);
    }

    private List<TypeInfo.Base> bases(BinaryReader reader) throws IOException {
        reader.setPointerIndex(reader.getPointerIndex() + BinaryReader.SIZEOF_INT);
        long count = reader.readNextUnsignedInt();
        long first = reader.getPointerIndex();
        long size = 2L * pointer;
        reader.setPointerIndex(first + count * size);
        return IOStream.adapt(LongStream.range(0, count).mapToObj(index -> first + index * size))
                .map(at ->
                        TypeInfo.Base.decode(
                                address(reader.readValue(at, pointer)),
                                reader.readValue(at + pointer, pointer)))
                .unwrap()
                .toList();
    }

    public Function<Address, String> names(List<TypeInfo> types) {
        ImmutableMap<Address, TypeInfo> indexed = Maps.uniqueIndex(types, TypeInfo::address);
        return address ->
                Optional.ofNullable(indexed.get(address))
                        .map(TypeInfo::name)
                        .or(() ->
                                symbol(address)
                                        .map(Symbol::getName)
                                        .map(name ->
                                                TYPEINFO_SYMBOL.matcher(name).replaceFirst("")))
                        .orElseGet(address::toString);
    }

    // --- [VTABLES]

    public enum Target {
        FUNCTION,
        IMPORT,
        CODE
    }

    public record Slot(Address address, Target target, Optional<String> name) {}

    public record Vtable(Address address, TypeInfo type, long offset, List<Slot> slots) {
        public String row() {
            return "%s %s %s offset=%s slots=%s"
                    .formatted(address, type.address(), type.name(), offset, slots.size());
        }

        public Stream<String> rows() {
            return Streams.mapWithIndex(
                    slots.stream(),
                    (slot, index) ->
                            "%s %s %s %s %s"
                                    .formatted(
                                            address,
                                            index,
                                            slot.address(),
                                            slot.target().name().toLowerCase(Locale.ROOT),
                                            slot.name().orElse("-")));
        }
    }

    private record Header(TypeInfo type, Address from) {}

    public Result.Parts<Vtable> vtables(List<TypeInfo> types) {
        AddressSet occupied =
                types.stream()
                        .collect(
                                () -> new AddressSet(code),
                                (set, type) -> set.add(type.address(), type.end()),
                                AddressSet::add);
        List<Header> headers =
                types.stream()
                        .flatMap(type ->
                                referrers(type.address()).map(from -> new Header(type, from)))
                        .filter(header -> !occupied.contains(header.from()))
                        .sorted(Comparator.comparing(Header::from))
                        .toList();
        AddressSet ends =
                headers.stream()
                        .map(Header::from)
                        .collect(
                                () -> new AddressSet(occupied),
                                (set, from) ->
                                        set.add(from.subtract(pointer), from.add(pointer - 1L)),
                                AddressSet::add);
        return Result.partition(headers.stream().flatMap(header -> vtable(header, ends)));
    }

    private Stream<Result<Vtable>> vtable(Header header, AddressSetView ends) {
        Address vtable = header.from().subtract(pointer);
        return switch (decode(
                vtable, "vtable", reader -> reader.readValue(vtable.getOffset(), pointer))) {
            case Result.Success(Long offset) when offset > 0 -> Stream.empty();
            case Result.Success(Long offset) -> {
                Result.Parts<Slot> slots = slots(header.from(), ends);
                yield Stream.concat(
                        Stream.of(
                                new Result.Success<>(
                                        new Vtable(vtable, header.type(), offset, slots.values()))),
                        slots.faults().stream().map(Result.Failure::new));
            }
            case Result.Failure(var faults) -> Stream.of(new Result.Failure<>(faults));
        };
    }

    private Result.Parts<Slot> slots(Address from, AddressSetView ends) {
        Stream<Address> entries =
                Stream.ofNullable(program.getMemory().getBlock(from))
                        .flatMap(block ->
                                Stream.iterate(
                                        from.add(pointer),
                                        at ->
                                                block.contains(at.add(pointer - 1L))
                                                        && !ends.contains(at),
                                        at -> at.add(pointer)));
        var readable =
                Gatherer.<Result<Optional<Slot>>, Result<Slot>>ofSequential((_, entry, down) ->
                        switch (entry) {
                            case Result.Success(var found) ->
                                    found.isPresent()
                                            && down.push(new Result.Success<>(found.get()));
                            case Result.Failure(var faults) -> {
                                down.push(new Result.Failure<>(faults));
                                yield false;
                            }
                        });
        return Result.partition(entries.map(this::entry).gather(readable));
    }

    private Result<Optional<Slot>> entry(Address at) {
        return decode(
                at, "slot", reader -> slot(address(reader.readValue(at.getOffset(), pointer))));
    }

    private Optional<Slot> slot(Address target) {
        var block = Optional.ofNullable(program.getMemory().getBlock(target));
        return Optional.ofNullable(program.getFunctionManager().getFunctionAt(target))
                .map(_ -> Target.FUNCTION)
                .or(() -> block.filter(MemoryBlock::isExternalBlock).map(_ -> Target.IMPORT))
                .or(() -> block.filter(MemoryBlock::isExecute).map(_ -> Target.CODE))
                .map(kind ->
                        new Slot(target, kind, symbol(target).map(name -> name.getName(true))));
    }

    // --- [USERS]

    public Stream<String> users(Vtable vtable) {
        return referrers(vtable.address().add(2L * pointer))
                .sorted()
                .map(from -> "%s %s %s".formatted(vtable.address(), from, container(from)));
    }

    private String container(Address address) {
        return Optional.ofNullable(program.getFunctionManager().getFunctionContaining(address))
                .map(function -> function.getName(true))
                .orElse("-");
    }
}
