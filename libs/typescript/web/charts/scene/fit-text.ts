import { pairs } from 'd3-array';
import { Array, Number, Option } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const WORDS = new Intl.Segmenter(undefined, { granularity: 'word' });

const LETTERS = new Intl.Segmenter(undefined, { granularity: 'grapheme' });

const BREAK = /(?<=[[\s\u{AD}\u{200B}]--[\u{A0}\u{2007}\u{202F}]])(?=\S)|(?<=[\p{L}\p{N}][\p{Pd}\/])(?=\p{L})|(?<=[[\p{Pe}\p{Po}]&&[\u{3000}-\u{303F}\u{FF00}-\u{FFEF}]])(?=[\p{L}\p{N}])/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const piecesOf = (text: string): readonly string[] =>
    text.split(BREAK).flatMap((piece) => {
        const words = [...WORDS.segment(piece)];
        const cuts = words.filter(({ isWordLike = false }, index) => isWordLike && words[index - 1]?.isWordLike === true).map(({ index }) => index);
        return pairs([0, ...cuts, piece.length], (start, end) => piece.slice(start, end));
    });

const resolveSoftHyphens = (line: string) =>
    line
        .trimEnd()
        .replace(/\u{AD}$/v, '-')
        .replaceAll('\u{AD}', '');

const wrap = (pieces: readonly string[], fits: (line: string) => boolean) =>
    Array.reduce(pieces, Array.empty<string>(), (lines, piece) => {
        const open = lines.at(-1) ?? '\n';
        return !open.endsWith('\n') && fits(resolveSoftHyphens(`${open}${piece}`)) ? [...lines.slice(0, -1), `${open}${piece}`] : [...lines, piece];
    });

const balance = (pieces: readonly string[], wrapped: readonly string[], measure: (line: string) => number) =>
    Array.unfold(wrapped, (lines) => {
        const widest = Number.ReducerMax.combineAll(lines.map((line) => measure(resolveSoftHyphens(line))));
        const narrower = (line: string) => measure(line) < widest;
        const next = wrap(pieces, narrower);
        return next.length === wrapped.length && next.every((line) => narrower(resolveSoftHyphens(line))) ? Option.some([next, next] as const) : Option.none();
    }).at(-1) ?? wrapped;

const cut = (wrapped: readonly string[], last: number, fits: (line: string) => boolean) => {
    const endingOf = (from: number) => {
        const rest = wrapped.slice(from).join('').replaceAll(/\s+/gv, ' ');
        const endings = Array.fromIterable(LETTERS.segment(rest)).flatMap(({ index, segment }) => (/[\s\p{Cf}\p{P}]/v.test(segment) ? [] : [`${rest.slice(0, index + segment.length)}…`]));
        return Option.map(Array.last(Array.takeWhile(endings, fits)), (ending) => [...wrapped.slice(0, from), ending]);
    };
    return Option.getOrElse(Array.findFirst(Array.range(0, last).toReversed(), endingOf), () => ['']);
};

const fitText = (text: string, { width, lines = 1, measure }: { readonly width: number; readonly lines?: number; readonly measure: (line: string) => number }) => {
    const pieces = piecesOf(text);
    const fits = (line: string) => measure(line) <= width;
    const wrapped = wrap(pieces, fits);
    const overflow = wrapped.findIndex((line, index) => index === lines || !fits(resolveSoftHyphens(line)));
    const fittedLines = overflow === -1 ? balance(pieces, wrapped, measure) : cut(wrapped, Math.min(overflow, lines - 1), fits);
    return { text: fittedLines.map(resolveSoftHyphens).join('\n'), whole: overflow === -1, scale: Math.min(1, width / measure(text)) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { fitText };
