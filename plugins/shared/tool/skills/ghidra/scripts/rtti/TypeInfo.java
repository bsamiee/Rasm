package rtti;

import module java.base;

import ghidra.program.model.address.Address;
import ghidra.program.model.symbol.Symbol;

// --- [MODELS] --------------------------------------------------------------------------

public record TypeInfo(
        Address address, Address end, TypeInfo.Kind kind, String name, List<TypeInfo.Base> bases) {

    // --- [KINDS]

    public enum Kind {
        CLASS("17__class_type_infoE"),
        SI("20__si_class_type_infoE"),
        VMI("21__vmi_class_type_infoE");

        private final String suffix;

        Kind(String suffix) {
            this.suffix = suffix;
        }

        static Optional<Kind> of(Symbol symbol) {
            return Arrays.stream(values())
                    .filter(kind -> symbol.getName().endsWith(kind.suffix))
                    .findFirst();
        }

        String label() {
            return name().toLowerCase(Locale.ROOT);
        }
    }

    public record Base(Address address, long offsetFlags) {}

    // --- [ROWS]

    public String row(Function<Address, String> names) {
        return Stream.concat(
                        Stream.of(address.toString(), kind.label(), name),
                        bases.stream()
                                .map(base ->
                                        "%s@%s/%s"
                                                .formatted(
                                                        names.apply(base.address()),
                                                        base.offsetFlags() >> 8,
                                                        base.offsetFlags() & 0xff)))
                .collect(Collectors.joining(" "));
    }
}
