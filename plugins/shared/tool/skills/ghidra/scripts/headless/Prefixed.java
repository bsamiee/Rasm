package headless;

import module java.base;

// --- [TYPES] ---------------------------------------------------------------------------

public interface Prefixed {
    String prefix();

    default String operand(String text) {
        return text.substring(prefix().length());
    }

    static <E extends Prefixed> Optional<E> match(Collection<E> cases, String text) {
        return cases.stream().filter(each -> text.startsWith(each.prefix())).findFirst();
    }
}
