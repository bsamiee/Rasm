package headers;

import module java.base;

import ghidra.app.util.cparser.CPP.DefineTable;

import org.apache.commons.lang3.mutable.MutableInt;

// --- [SERVICES] ------------------------------------------------------------------------

public final class MacroTable extends DefineTable {
    private static final Pattern TOKEN =
            Pattern.compile("\"(?:\\\\.|[^\"\\\\])*\"?|'(?:\\\\.|[^'\\\\])*'?|[(),]|[^\"'(),]+");

    private enum Piece {
        OPEN,
        CLOSE,
        DELIMITER,
        TEXT
    }

    // --- [ARGUMENTS]

    @Override
    public String getParams(StringBuffer buf, int start, char endChar) {
        int end = buf.length();
        String stop = String.valueOf(endChar);
        boolean rest = endChar == 0 && (start == 0 || buf.charAt(start - 1) == ',');
        return start >= end || rest
                ? buf.substring(Math.min(start, end))
                : buf.substring(
                        start,
                        TOKEN.matcher(buf)
                                .region(start, end)
                                .results()
                                .gather(
                                        Gatherer.<MatchResult, MutableInt, Integer>ofSequential(
                                                MutableInt::new,
                                                Gatherer.Integrator.of((depth, token, sink) ->
                                                        switch (piece(token.group(), stop)) {
                                                            case OPEN -> {
                                                                depth.increment();
                                                                yield true;
                                                            }
                                                            case CLOSE -> {
                                                                int level = depth.decrementAndGet();
                                                                if (level < 0) {
                                                                    sink.push(token.start());
                                                                    yield false;
                                                                }
                                                                if (level == 0 && endChar == 0) {
                                                                    sink.push(token.end());
                                                                    yield false;
                                                                }
                                                                yield true;
                                                            }
                                                            case DELIMITER -> {
                                                                if (depth.intValue() == 0) {
                                                                    sink.push(token.start());
                                                                    yield false;
                                                                }
                                                                yield true;
                                                            }
                                                            case TEXT -> true;
                                                        })))
                                .findFirst()
                                .orElse(end));
    }

    private static Piece piece(String text, String stop) {
        return switch (text) {
            case "(" -> Piece.OPEN;
            case ")" -> Piece.CLOSE;
            case String delimiter when delimiter.equals(stop) -> Piece.DELIMITER;
            case String _ -> Piece.TEXT;
        };
    }
}
