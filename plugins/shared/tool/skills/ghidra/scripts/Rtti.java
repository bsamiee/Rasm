import module java.base;

import com.google.common.collect.Streams;

import ghidra.app.script.GhidraScript;
import ghidra.app.util.bin.BinaryReader;
import ghidra.app.util.bin.MemoryByteProvider;
import ghidra.program.model.address.Address;
import ghidra.program.model.address.AddressSet;
import ghidra.program.model.address.AddressSetView;
import ghidra.program.model.mem.Memory;
import ghidra.program.model.mem.MemoryBlock;
import ghidra.program.model.symbol.Reference;
import ghidra.program.model.symbol.Symbol;

import headless.Arguments;
import headless.Report;

import org.apache.commons.io.function.IOStream;

import util.CollectionUtils;

// --- [COMPOSITION] ---------------------------------------------------------------------

public class Rtti extends GhidraScript {

    // --- [LAYOUT]

    private static final Pattern TYPEINFO_SYMBOL = Pattern.compile("^_*ZTI");

    enum Kind {
        CLASS("17__class_type_infoE"),
        SI("20__si_class_type_infoE"),
        VMI("21__vmi_class_type_infoE");

        final String suffix;

        Kind(String suffix) {
            this.suffix = suffix;
        }

        static Optional<Kind> of(Symbol symbol) {
            return Arrays.stream(values())
                    .filter(kind -> symbol.getName().endsWith(kind.suffix))
                    .findFirst();
        }
    }

    private static <T> Report.Result<T> decode(
            BinaryReader image,
            Address address,
            String subject,
            BinaryReader.ReaderFunction<T> parse) {
        try {
            return new Report.Success<>(parse.get(image.clone(address.getOffset())));
        } catch (IOException exception) {
            return new Report.Failure<>(
                    "%s %s reads unmapped memory: %s"
                            .formatted(
                                    address,
                                    subject,
                                    Objects.requireNonNullElseGet(
                                            exception.getMessage(), exception::toString)));
        }
    }

    private Address target(BinaryReader reader) throws IOException {
        long word = reader.readNextValue(currentProgram.getDefaultPointerSize());
        return currentProgram
                .getAddressFactory()
                .getDefaultAddressSpace()
                .getTruncatedAddress(word & Long.MAX_VALUE, true);
    }

    private Stream<Address> referrers(Address address) {
        return CollectionUtils.asStream(
                        currentProgram.getReferenceManager().getReferencesTo(address))
                .map(Reference::getFromAddress)
                .filter(Address::isMemoryAddress);
    }

    // --- [TYPEINFO]

    record Base(Address address, long offsetFlags) {}

    record TypeInfo(Address address, Address end, Kind kind, String name, List<Base> bases) {
        String row(Function<Address, String> names) {
            return "%s %s %s%s"
                    .formatted(
                            address,
                            kind.name().toLowerCase(Locale.ROOT),
                            name,
                            bases.stream()
                                    .map(base ->
                                            " %s@%s/%s"
                                                    .formatted(
                                                            names.apply(base.address()),
                                                            base.offsetFlags() >> 8,
                                                            base.offsetFlags() & 0xff))
                                    .collect(Collectors.joining()));
        }
    }

    private Report.Result<TypeInfo> typeinfo(BinaryReader image, Address address, Kind kind) {
        int pointer = currentProgram.getDefaultPointerSize();
        return decode(
                image,
                address,
                kind.name().toLowerCase(Locale.ROOT),
                reader -> {
                    reader.setPointerIndex(address.getOffset() + pointer);
                    String name = reader.readAsciiString(target(reader).getOffset());
                    List<Base> bases =
                            switch (kind) {
                                case CLASS -> List.of();
                                case SI -> List.of(new Base(target(reader), 2));
                                case VMI -> {
                                    reader.setPointerIndex(
                                            reader.getPointerIndex() + BinaryReader.SIZEOF_INT);
                                    yield IOStream.iterate(reader, _ -> reader)
                                            .limit(reader.readNextUnsignedInt())
                                            .map(entry ->
                                                    new Base(
                                                            target(entry),
                                                            entry.readNextValue(pointer)))
                                            .unwrap()
                                            .toList();
                                }
                            };
                    Address end = address.getNewAddress(reader.getPointerIndex() - 1);
                    return new TypeInfo(address, end, kind, name, bases);
                });
    }

    // --- [VTABLES]

    record Vtable(Address address, TypeInfo type, long offset, List<String> slots) {}

    private Optional<String> slot(Address target) {
        var block = Optional.ofNullable(getMemoryBlock(target));
        return Optional.ofNullable(getFunctionAt(target))
                .map(_ -> "function")
                .or(() -> block.filter(MemoryBlock::isExternalBlock).map(_ -> "import"))
                .or(() -> block.filter(MemoryBlock::isExecute).map(_ -> "code"))
                .map(kind ->
                        "%s %s %s"
                                .formatted(
                                        target,
                                        kind,
                                        Optional.ofNullable(getSymbolAt(target))
                                                .map(symbol -> symbol.getName(true))
                                                .orElse("-")));
    }

    // --- [EXECUTION]

    @Override
    public void run() throws Exception {
        Path out = new Arguments.Usage(getScriptName(), "<out>").only(getScriptArgs());
        Memory memory = currentProgram.getMemory();
        AddressSetView code = memory.getExecuteSet();
        int pointer = currentProgram.getDefaultPointerSize();
        var image =
                new BinaryReader(
                        MemoryByteProvider.createDefaultAddressSpaceByteProvider(
                                currentProgram, false),
                        !memory.isBigEndian());
        List<Report.Result<TypeInfo>> parsed =
                CollectionUtils.asStream(
                                currentProgram
                                        .getSymbolTable()
                                        .getSymbolIterator("*__cxxabiv1*", true))
                        .flatMap(symbol -> {
                            Address vtable = symbol.getAddress();
                            Stream<Address> targets =
                                    vtable.isMemoryAddress()
                                            ? Stream.of(vtable, vtable.add(2L * pointer))
                                            : Stream.of(vtable);
                            return Kind.of(symbol).stream()
                                    .flatMap(kind ->
                                            targets.flatMap(this::referrers)
                                                    .filter(from -> !code.contains(from))
                                                    .distinct()
                                                    .map(from -> typeinfo(image, from, kind)));
                        })
                        .toList();
        List<TypeInfo> types =
                parsed.stream()
                        .flatMap(Report.Result::values)
                        .sorted(Comparator.comparing(TypeInfo::address))
                        .toList();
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
        List<Report.Result<Vtable>> read =
                headers.stream()
                        .flatMap(entry -> {
                            Address from = entry.getValue();
                            Address vtable = from.subtract(pointer);
                            Address point = from.add(pointer);
                            MemoryBlock block = memory.getBlock(from);
                            Stream<Report.Result<String>> slots =
                                    Stream.iterate(
                                                    point,
                                                    at -> block.contains(at) && !ends.contains(at),
                                                    at -> at.add(pointer))
                                            .map(at ->
                                                    decode(image, at, "slot", this::target)
                                                            .map(this::slot))
                                            .takeWhile(slot ->
                                                    slot.values().allMatch(Optional::isPresent))
                                            .map(slot -> slot.map(Optional::orElseThrow));
                            return Stream.of(
                                            decode(
                                                    image,
                                                    vtable,
                                                    "vtable",
                                                    reader -> reader.readNextValue(pointer)))
                                    .filter(top -> top.values().allMatch(offset -> offset <= 0))
                                    .map(top ->
                                            top.flatMap(offset ->
                                                    Report.all(slots)
                                                            .map(rows ->
                                                                    new Vtable(
                                                                            vtable,
                                                                            entry.getKey(),
                                                                            offset,
                                                                            rows))));
                        })
                        .toList();
        List<Vtable> vtables =
                read.stream()
                        .flatMap(Report.Result::values)
                        .sorted(Comparator.comparing(Vtable::address))
                        .toList();
        Map<Address, String> named =
                types.stream()
                        .collect(
                                Collectors.toMap(
                                        TypeInfo::address, TypeInfo::name, (first, _) -> first));
        Function<Address, String> names =
                address ->
                        Optional.ofNullable(named.get(address))
                                .or(() ->
                                        Optional.ofNullable(getSymbolAt(address))
                                                .map(Symbol::getName)
                                                .map(name ->
                                                        TYPEINFO_SYMBOL
                                                                .matcher(name)
                                                                .replaceFirst("")))
                                .orElseGet(address::toString);
        var sections =
                List.of(
                        Report.Section.rows(
                                "TYPEINFO", types.stream().map(type -> type.row(names)).toList()),
                        Report.Section.rows(
                                "VTABLES",
                                vtables.stream()
                                        .map(vtable ->
                                                "%s %s %s offset=%s slots=%s"
                                                        .formatted(
                                                                vtable.address(),
                                                                vtable.type().address(),
                                                                vtable.type().name(),
                                                                vtable.offset(),
                                                                vtable.slots().size()))
                                        .toList()),
                        Report.Section.rows(
                                "SLOTS",
                                vtables.stream()
                                        .flatMap(vtable ->
                                                Streams.mapWithIndex(
                                                        vtable.slots().stream(),
                                                        (slot, index) ->
                                                                "%s %s %s"
                                                                        .formatted(
                                                                                vtable.address(),
                                                                                index,
                                                                                slot)))
                                        .toList()),
                        Report.Section.rows(
                                "USERS",
                                vtables.stream()
                                        .flatMap(vtable ->
                                                referrers(vtable.address().add(2L * pointer))
                                                        .sorted()
                                                        .map(from ->
                                                                "%s %s %s"
                                                                        .formatted(
                                                                                vtable.address(),
                                                                                from,
                                                                                Optional.ofNullable(
                                                                                                getFunctionContaining(
                                                                                                        from))
                                                                                        .map(
                                                                                                function ->
                                                                                                        function
                                                                                                                .getName(
                                                                                                                        true))
                                                                                        .orElse(
                                                                                                "-"))))
                                        .toList()),
                        Report.Section.rows(
                                "FAILED",
                                Stream.concat(parsed.stream(), read.stream())
                                        .flatMap(Report.Result::failures)
                                        .toList()));
        println(Report.write(out, currentProgram, sections, List.of()));
    }
}
