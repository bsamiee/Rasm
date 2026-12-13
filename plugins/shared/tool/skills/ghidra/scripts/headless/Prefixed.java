package headless;

import module java.base;

// --- [TYPES] ---------------------------------------------------------------------------

@FunctionalInterface
public interface Prefixed {
    String prefix();

    default String operand(String text) {
        return text.substring(prefix().length());
    }

    static <E extends Enum<E> & Prefixed> Optional<E> match(Class<E> cases, String text) {
        return EnumSet.allOf(cases).stream()
                .filter(each -> text.startsWith(each.prefix()))
                .findFirst();
    }
}
