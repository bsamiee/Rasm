package annotation;

import module java.base;

import headless.Fault;
import headless.Result;

import org.apache.commons.lang3.StringUtils;

// --- [MODELS] --------------------------------------------------------------------------

public sealed interface Local {
    String local();

    record Removal(String local, Predicate<String> matcher) implements Local {}

    record Rename(String local, String name, Optional<String> type) implements Local {
        String text() {
            return "%s -> %s".formatted(local, type.map(each -> name + ":" + each).orElse(name));
        }
    }

    // --- [PARSING]

    static Result<Local> of(String entry) {
        return entry.contains("=")
                ? of(
                        StringUtils.substringBeforeLast(entry, "=").strip(),
                        StringUtils.substringAfterLast(entry, "=").strip())
                : new Result.Failure<>(new Fault.Invalid("Local", entry.strip(), "holds no `=`"));
    }

    private static Result<Local> of(String local, String target) {
        String name = StringUtils.substringBefore(target, ":").strip();
        return switch (name) {
            case "" ->
                    (local.startsWith("re:")
                                    ? Result.<Predicate<String>>attempt(
                                                    () -> Pattern.compile(local.substring("re:".length()))
                                                            .asMatchPredicate(),
                                                    PatternSyntaxException.class)
                                            .mapFaults(fault -> new Fault.Within("Local", local, fault))
                                    : new Result.Success<Predicate<String>>(local::equals))
                            .map(matcher -> new Removal(local, matcher));
            case String _ when local.startsWith("re:") ->
                    new Result.Failure<>(
                            new Fault.Invalid("Local", local, "renames by regex, which names no single local"));
            case String _ ->
                    new Result.Success<>(
                            new Rename(
                                    local,
                                    name,
                                    Optional.of(StringUtils.substringAfter(target, ":").strip())
                                            .filter(Predicate.not(String::isEmpty))));
        };
    }
}
