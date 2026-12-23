package rtti;

import module java.base;

import com.google.common.collect.Sets;

import ghidra.program.model.address.Address;
import ghidra.program.model.symbol.Symbol;

// --- [TYPES] ---------------------------------------------------------------------------

public record TypeInfo(
        Address address, Address end, TypeInfo.Kind kind, String name, List<TypeInfo.Base> bases) {

    // --- [KINDS]

    public enum Kind {
        CLASS("17__class_type_infoE"),
        SI("20__si_class_type_infoE"),
        VMI("21__vmi_class_type_infoE");

        private final String suffix;
        private final String shortName = name().toLowerCase(Locale.ROOT);

        Kind(String suffix) {
            this.suffix = suffix;
        }

        boolean names(Symbol symbol) {
            return symbol.getName().endsWith(suffix);
        }

        String label() {
            return shortName;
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
        static Base single(Address address) {
            return new Base(address, 0, Set.of(Flag.PUBLIC));
        }

        static Base decode(Address address, long offsetFlags) {
            return new Base(
                    address,
                    offsetFlags >> 8,
                    Arrays.stream(Flag.values())
                            .filter(flag -> (offsetFlags & flag.mask) != 0)
                            .collect(Sets.toImmutableEnumSet()));
        }

        String text(Function<Address, String> names) {
            String words =
                    flags.stream()
                            .map(flag -> flag.name().toLowerCase(Locale.ROOT))
                            .collect(Collectors.joining(","));
            return "%s@%s/%s"
                    .formatted(names.apply(address), offset, words.isEmpty() ? "-" : words);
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
