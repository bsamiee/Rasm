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
        private final String label = name().toLowerCase(Locale.ROOT);

        Kind(String suffix) {
            this.suffix = suffix;
        }

        boolean names(Symbol symbol) {
            return symbol.getName().endsWith(suffix);
        }

        String label() {
            return label;
        }
    }

    // --- [BASES]

    public enum Flag {
        VIRTUAL(1),
        PUBLIC(2);

        private final long mask;

        Flag(long mask) {
            this.mask = mask;
        }
    }

    public record Base(Address address, long offset, Set<Flag> flags) {
        static Base decode(Address address, long offsetFlags) {
            return new Base(
                    address,
                    offsetFlags >> 8,
                    Arrays.stream(Flag.values())
                            .filter(flag -> (offsetFlags & flag.mask) != 0)
                            .collect(Collectors.toCollection(() -> EnumSet.noneOf(Flag.class))));
        }

        String text(Function<Address, String> names) {
            return "%s@%s/%s"
                    .formatted(
                            names.apply(address),
                            offset,
                            flags.isEmpty()
                                    ? "-"
                                    : flags.stream()
                                            .map(flag -> flag.name().toLowerCase(Locale.ROOT))
                                            .collect(Collectors.joining(",")));
        }
    }

    // --- [ROWS]

    public String row(Function<Address, String> names) {
        return Stream.concat(
                        Stream.of(address.toString(), kind.label(), name),
                        bases.stream().map(base -> base.text(names)))
                .collect(Collectors.joining(" "));
    }
}
