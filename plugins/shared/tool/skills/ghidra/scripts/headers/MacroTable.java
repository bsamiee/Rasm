package headers;

import module java.base;

import ghidra.app.util.cparser.CPP.DefineTable;

import org.apache.commons.lang3.mutable.MutableInt;

// --- [SERVICES] ------------------------------------------------------------------------

public final class MacroTable extends DefineTable {
    private static final Pattern TOKEN =
            Pattern.compile("\"(?:\\\\.|[^\"\\\\])*\"?|'(?:\\\\.|[^'\\\\])*'?|[(),]|[^\"'(),]+");

    // --- [ARGUMENTS]

    @Override
    public String getParams(StringBuffer buf, int start, char endChar) {
        int end = buf.length();
        String stop = String.valueOf(endChar);
        return start >= end || endChar == 0 && (start == 0 || buf.charAt(start - 1) == ',')
                ? buf.substring(Math.min(start, end))
                : TOKEN.matcher(buf)
                        .region(start, end)
                        .results()
                        .gather(
                                Gatherer.<MatchResult, MutableInt, Integer>ofSequential(
                                        MutableInt::new,
                                        Gatherer.Integrator.ofGreedy((depth, token, sink) -> {
                                            String text = token.group();
                                            int level =
                                                    depth.addAndGet(
                                                            switch (text) {
                                                                case "(" -> 1;
                                                                case ")" -> -1;
                                                                case String _ -> 0;
                                                            });
                                            return level < 0 || level == 0 && text.equals(stop)
                                                    ? sink.push(token.start())
                                                    : level != 0
                                                            || endChar != 0
                                                            || !text.equals(")")
                                                            || sink.push(token.end());
                                        })))
                        .findFirst()
                        .map(position -> buf.substring(start, position))
                        .orElseGet(() -> buf.substring(start));
    }
}
