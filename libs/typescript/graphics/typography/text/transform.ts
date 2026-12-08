import { Array, Data, Equal, Function, Number, Option, Record, Struct } from 'effect';
import { CaseMapper, CodePointMapData8, type CodePointRangeIterator, CodePointSetData, EastAsianWidth, GeneralCategory, HangulSyllableType, LeadingAdjustment, Locale, TrailingCase } from 'icu';
import type { CharacterStyle } from '#/style/character';
import { Span } from '#/text/span';
import { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Piece = { readonly source: Span; readonly text: string };
type Unit = { readonly text: string; readonly span: Span; readonly locale: Locale; readonly capitals: readonly { readonly unit: Span; readonly word: Span }[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTEXT = /^[\p{Cased}\p{Case_Ignorable}]+$/u;
const LETTER = /^[\p{L}\p{N}]/u;
const LOWERCASE = /^\p{Lowercase}/u;
const TITLECASE = { leadingAdjustment: LeadingAdjustment.None, trailingCase: TrailingCase.Unchanged };
const EAST_ASIAN_WIDTHS = CodePointMapData8.createEastAsianWidth();
const WIDTHS = {
    Fullwidth: (variant: string, decomposition: string) => [decomposition, variant] as const,
    Halfwidth: (variant: string, decomposition: string) => [variant, decomposition] as const,
} as const satisfies Partial<Record<keyof typeof EastAsianWidth, (variant: string, decomposition: string) => readonly [string, string]>>;
const MAPPINGS = Record.map(
    {
        kana: 'ぁあぃいぅうぇえぉおゕかゖけ𛄲こっつゃやゅゆょよゎわ𛅐ゐ𛅑ゑ𛅒をァアィイゥウェエォオヵカㇰクヶケ𛅕コㇱシㇲスッツㇳトㇴヌㇵハㇶヒㇷフㇸヘㇹホㇺムャヤュユョヨㇻラㇼリㇽルㇾレㇿロヮワ𛅤ヰ𛅥ヱ𛅦ヲ𛅧ンｧｱｨｲｩｳｪｴｫｵｯﾂｬﾔｭﾕｮﾖ',
        italic: 'A𝐴B𝐵C𝐶D𝐷E𝐸F𝐹G𝐺H𝐻I𝐼J𝐽K𝐾L𝐿M𝑀N𝑁O𝑂P𝑃Q𝑄R𝑅S𝑆T𝑇U𝑈V𝑉W𝑊X𝑋Y𝑌Z𝑍a𝑎b𝑏c𝑐d𝑑e𝑒f𝑓g𝑔hℎi𝑖j𝑗k𝑘l𝑙m𝑚n𝑛o𝑜p𝑝q𝑞r𝑟s𝑠t𝑡u𝑢v𝑣w𝑤x𝑥y𝑦z𝑧ı𝚤ȷ𝚥Α𝛢Β𝛣Γ𝛤Δ𝛥Ε𝛦Ζ𝛧Η𝛨Θ𝛩Ι𝛪Κ𝛫Λ𝛬Μ𝛭Ν𝛮Ξ𝛯Ο𝛰Π𝛱Ρ𝛲ϴ𝛳Σ𝛴Τ𝛵Υ𝛶Φ𝛷Χ𝛸Ψ𝛹Ω𝛺∇𝛻α𝛼β𝛽γ𝛾δ𝛿ε𝜀ζ𝜁η𝜂θ𝜃ι𝜄κ𝜅λ𝜆μ𝜇ν𝜈ξ𝜉ο𝜊π𝜋ρ𝜌ς𝜍σ𝜎τ𝜏υ𝜐φ𝜑χ𝜒ψ𝜓ω𝜔∂𝜕ϵ𝜖ϑ𝜗ϰ𝜘ϕ𝜙ϱ𝜚ϖ𝜛',
    },
    (pairs) => new Map(Array.chunksOf(Array.fromIterable(pairs), 2).map((pair) => [Array.headNonEmpty(pair), Array.lastNonEmpty(pair)] as const)),
);

// --- [MODELS] --------------------------------------------------------------------------

class TextTransform extends Data.Class<{ readonly text: string; readonly offset: (at: number) => number }> {
    static readonly of = (text: string, runs: readonly { readonly span: Span; readonly style: Pick<CharacterStyle, 'transform' | 'language'> }[]): TextTransform => {
        const units = Array.match(
            runs.map((run, index) => ({
                ...run,
                joins: Option.exists(Array.get(runs, index - 1), (previous) => previous.span.end === run.span.start && CASES[run.style.transform.case].merges && Equal.equals(Struct.pick(previous.style, ['transform', 'language']), Struct.pick(run.style, ['transform', 'language']))),
            })),
            {
                onEmpty: Array.empty,
                onNonEmpty: Array.groupWith((next) => next.joins),
            },
        ).map((group) => ({ span: Span.make({ start: Array.headNonEmpty(group).span.start, end: Array.lastNonEmpty(group).span.end }), style: Array.headNonEmpty(group).style }));
        const capitals = units.some(({ style: { transform } }) => CASES[transform.case].words)
            ? Words.of(
                  text,
                  runs.map(({ span, style: { language } }) => ({ span, language })),
              )
                  .words.filter(Words.Word.$is('Letter'))
                  .flatMap((word) =>
                      Array.findFirst(Span.graphemes(text, word.span), (unit) => LETTER.test(unit.slice(text))).pipe(
                          Option.filter((unit) => LOWERCASE.test(unit.slice(text))),
                          Option.map((unit) => ({ unit, word: word.span })),
                          Option.toArray,
                      ),
                  )
            : [];
        const pieces = tile(
            text,
            Span.of(text),
            units.flatMap(({ span, style: { transform, language } }) => {
                const cased = CASES[transform.case].pieces({ text, span, locale: Option.match(language, { onNone: () => Locale.unknown(), onSome: Locale.fromString }), capitals });
                return Array.match(
                    Struct.keys(POINTS)
                        .filter((key) => transform[key])
                        .map((key) => POINTS[key]()),
                    {
                        onEmpty: () => cased,
                        onNonEmpty: (maps) => {
                            const remapped = (part: string) =>
                                Iterator.from(part)
                                    .map((character) => maps.reduce((current, map) => map.get(current) ?? current, character))
                                    .toArray()
                                    .join('');
                            return cased.flatMap((piece) => {
                                const mapped = remapped(piece.text);
                                return mapped.length === piece.text.length || piece.text.length !== piece.source.length
                                    ? [{ source: piece.source, text: mapped }]
                                    : Span.graphemes(piece.text).map((part) => ({ source: Span.make({ start: piece.source.start + part.start, end: piece.source.start + part.end }), text: remapped(part.slice(piece.text)) }));
                            });
                        },
                    },
                );
            }),
        );
        const [end, offsets] = Array.mapAccum(pieces, 0, (target, piece) => [target + piece.text.length, Array.makeBy(piece.source.length, (unit) => target + Number.clamp(piece.text.length - 1, { minimum: 0, maximum: unit }))] as const);
        const table = [...offsets.flat(), end];
        return new TextTransform({ text: pieces.map(Struct.get('text')).join(''), offset: (at) => table[at] ?? at });
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decomposed = (point: number) => String.fromCodePoint(point).normalize('NFKD');
const decomposes = (point: number) => decomposed(point) !== String.fromCodePoint(point);
const sliced = (text: string, source: Span): Piece => ({ source, text: source.slice(text) });
const codePoints = (ranges: CodePointRangeIterator): readonly number[] =>
    Array.unfold(ranges, (iterator) =>
        Option.map(
            Option.liftPredicate(iterator.next(), (range) => !range.done),
            (range) => [Array.range(range.start, range.end), iterator] as const,
        ),
    ).flat();
const tile = (text: string, span: Span, pieces: readonly Piece[]): readonly Piece[] => {
    const [end, placed] = Array.mapAccum(pieces, span.start, (cursor, piece) => [piece.source.end, [sliced(text, Span.make({ start: cursor, end: piece.source.start })), piece] as const] as const);
    return [...placed.flat(), sliced(text, Span.make({ start: end, end: span.end }))].filter(({ source }) => source.length > 0);
};
const aligned = ({ text, span, locale }: Unit, map: (part: string, locale: Locale) => string): readonly Piece[] =>
    Array.match(Span.graphemes(text, span), {
        onEmpty: Array.empty,
        onNonEmpty: Array.groupWith((next, head) => CONTEXT.test(next.slice(text)) && CONTEXT.test(head.slice(text))),
    }).flatMap((group) => {
        const source = Span.make({ start: Array.headNonEmpty(group).start, end: Array.lastNonEmpty(group).end });
        const whole = map(source.slice(text), locale);
        const lengths = group.length === 1 ? [whole.length] : group.map((grapheme) => map(grapheme.slice(text), locale).length);
        return Number.sumAll(lengths) === whole.length ? Array.mapAccum(Array.zip(group, lengths), 0, (at, [grapheme, length]) => [at + length, { source: grapheme, text: whole.slice(at, at + length) }] as const)[1] : [{ source, text: whole }];
    });
const widths = Function.memoize((data: CodePointMapData8): ReadonlyMap<string, string> => {
    const variants = Record.values(Record.map(WIDTHS, (pair, width) => ({ pair, points: codePoints(data.iterRangesForValue(EastAsianWidth[width].toIntegerValue())).filter(decomposes) })));
    const held = new Set(variants.flatMap(Struct.get('points')));
    const compatibility = Map.groupBy(
        codePoints(CodePointSetData.createChangesWhenNfkcCasefolded().iterRanges()).filter((point) => decomposes(point) && !held.has(point)),
        decomposed,
    );
    return new Map(
        variants.flatMap(({ pair, points }) =>
            points.flatMap((point) =>
                Option.liftPredicate(decomposed(point), (decomposition) => Option.exists(Option.fromUndefinedOr(decomposition.codePointAt(0)), (first) => String.fromCodePoint(first) === decomposition && HangulSyllableType.forChar(first) === HangulSyllableType.NotApplicable)).pipe(
                    Option.orElse(() =>
                        Option.map(
                            Array.findFirst(compatibility.get(decomposed(point)) ?? [], (other) => GeneralCategory.forChar(other) === GeneralCategory.forChar(point)),
                            String.fromCodePoint,
                        ),
                    ),
                    Option.map((counterpart) => pair(String.fromCodePoint(point), counterpart)),
                    Option.toArray,
                ),
            ),
        ),
    );
});
const CASES = {
    none: { merges: true, words: false, pieces: ({ text, span }) => [sliced(text, span)] },
    uppercase: { merges: true, words: false, pieces: (unit) => aligned(unit, CaseMapper.uppercaseWithCompiledData) },
    lowercase: { merges: true, words: false, pieces: (unit) => aligned(unit, CaseMapper.lowercaseWithCompiledData) },
    capitalize: {
        merges: true,
        words: true,
        pieces: ({ text, span, locale, capitals }) =>
            tile(
                text,
                span,
                capitals
                    .filter(({ unit }) => span.contains(unit.start) && unit.end <= span.end)
                    .flatMap(({ unit, word }) => {
                        const rest = Span.make({ start: unit.end, end: Math.min(word.end, span.end) });
                        const titled = CaseMapper.titlecaseSegmentWithOnlyCaseCompiledData(text.slice(unit.start, rest.end), locale, TITLECASE);
                        const cut = titled.length - rest.length;
                        return [
                            { source: unit, text: titled.slice(0, cut) },
                            { source: rest, text: titled.slice(cut) },
                        ];
                    }),
            ),
    },
    'math-auto': { merges: false, words: false, pieces: ({ text, span }) => [{ source: span, text: MAPPINGS.italic.get(span.slice(text)) ?? span.slice(text) }] },
} as const satisfies Record<CharacterStyle['transform']['case'], { readonly merges: boolean; readonly words: boolean; pieces(unit: Unit): readonly Piece[] }>;
const POINTS = {
    fullWidth: () => widths(EAST_ASIAN_WIDTHS),
    fullSizeKana: () => MAPPINGS.kana,
} as const satisfies Record<Exclude<keyof CharacterStyle['transform'], 'case'>, () => ReadonlyMap<string, string>>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextTransform };
