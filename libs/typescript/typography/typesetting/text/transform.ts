import { CaseMapper, CodePointMapData8, CodePointSetData, EastAsianWidth, GeneralCategory, HangulSyllableType, LeadingAdjustment, Locale, Script, TrailingCase } from '@rasm/icu/icu4x';
import { Array, Equal, Function, Number, Option, type Record, Struct } from 'effect';
import { ItalicMappings } from '#/generated/italic-mappings';
import type { CharacterStyle } from '#/style/character';
import type { ParagraphStyle } from '#/style/paragraph';
import { Segmentation } from '#/text/segmentation';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const CONTEXT = /^[\p{Case_Ignorable}\p{Cased}]+$/v;
const EAST_ASIAN_WIDTHS = CodePointMapData8.createEastAsianWidth();
const JOINED = new Set([EastAsianWidth.Fullwidth, EastAsianWidth.Wide, EastAsianWidth.Halfwidth]);
const LETTER = /^[\p{L}\p{N}]/v;
const LOWERCASE = /^\p{Lowercase}/v;
const SHARED = ['transform', 'language', 'numberingSystem'] as const;
const SPACES = /(?<run>[\t\n ]+)/v;
const TITLECASE = { leadingAdjustment: LeadingAdjustment.None, trailingCase: TrailingCase.Unchanged };

const KANA = new Map(
    Array.chunksOf(Array.fromIterable('ぁあぃいぅうぇえぉおゕかゖけ𛄲こっつゃやゅゆょよゎわ𛅐ゐ𛅑ゑ𛅒をァアィイゥウェエォオヵカㇰクヶケ𛅕コㇱシㇲスッツㇳトㇴヌㇵハㇶヒㇷフㇸヘㇹホㇺムャヤュユョヨㇻラㇼリㇽルㇾレㇿロヮワ𛅤ヰ𛅥ヱ𛅦ヲ𛅧ンｧｱｨｲｩｳｪｴｫｵｯﾂｬﾔｭﾕｮﾖ'), 2).map(
        (pair) => [Array.headNonEmpty(pair), Array.lastNonEmpty(pair)] as const,
    ),
);

// --- [TYPES] ---------------------------------------------------------------------------

type Piece = { readonly source: Span; readonly text: string };
type Unit = { readonly text: string; readonly span: Span; readonly locale: Locale; readonly capitals: readonly { readonly unit: Span; readonly word: Span }[] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decomposed = (point: number) => String.fromCodePoint(point).normalize('NFKD');
const decomposes = (point: number) => decomposed(point) !== String.fromCodePoint(point);

const edit = (edits: readonly Piece[]) => {
    const pieces = edits.filter(({ source }) => source.length > 0);
    const [end, offsets] = Array.mapAccum(pieces, 0, (offset, { source, text }) => [offset + text.length, Array.makeBy(source.length, (unit) => offset + Number.clamp(unit, { minimum: 0, maximum: Math.max(0, text.length - 1) }))] as const);
    const positions = offsets.flat();
    return { text: pieces.map(Struct.get('text')).join(''), offset: (index: number) => positions[index] ?? end };
};

const tile = (text: string, span: Span, pieces: readonly Piece[]): readonly Piece[] => {
    const copy = (start: number, end: number): Piece => ({ source: Span.between(start, end), text: text.slice(start, end) });
    const [end, tiles] = Array.mapAccum(pieces, span.start, (cursor, piece) => [piece.source.end, [copy(cursor, piece.source.start), piece]] as const);
    return [...tiles.flat(), copy(end, span.end)];
};

const aligned = ({ text, span, locale }: Unit, map: (part: string, locale: Locale) => string): readonly Piece[] =>
    Array.match(Span.graphemes(text, span), { onEmpty: Array.empty, onNonEmpty: Array.groupWith((next, head) => CONTEXT.test(next.slice(text)) && CONTEXT.test(head.slice(text))) }).flatMap((group) => {
        const source = Span.hull(group);
        const whole = map(source.slice(text), locale);
        const lengths = group.length === 1 ? [whole.length] : group.map((grapheme) => map(grapheme.slice(text), locale).length);
        return Number.sumAll(lengths) === whole.length ? Array.mapAccum(Array.zip(group, lengths), 0, (offset, [grapheme, length]) => [offset + length, { source: grapheme, text: whole.slice(offset, offset + length) }] as const)[1] : [{ source, text: whole }];
    });

const widths = Function.memoize((data: CodePointMapData8): ReadonlyMap<string, string> => {
    const variants = [EastAsianWidth.Fullwidth, EastAsianWidth.Halfwidth].flatMap((width) =>
        Array.fromIterable(data.iterRangesForValue(width.toIntegerValue()))
            .filter(decomposes)
            .map((point) => ({ point, width })),
    );
    const widthPoints = new Set(variants.map(Struct.get('point')));
    const compatibility = Map.groupBy(
        Array.fromIterable(CodePointSetData.createChangesWhenNfkcCasefolded().iterRanges()).filter((point) => decomposes(point) && !widthPoints.has(point)),
        decomposed,
    );
    return new Map(
        variants.flatMap(({ point, width }) => {
            const [first = '', ...rest] = decomposed(point);
            const plain = rest.length === 0 && HangulSyllableType.forChar(first.codePointAt(0) ?? 0) === HangulSyllableType.NotApplicable;
            const counterpart = plain
                ? first
                : compatibility
                      .get(decomposed(point))
                      ?.filter((other) => GeneralCategory.forChar(other) === GeneralCategory.forChar(point))
                      .map((other) => String.fromCodePoint(other))[0];
            return Array.fromNullishOr(counterpart).map((other) => (width === EastAsianWidth.Fullwidth ? ([other, String.fromCodePoint(point)] as const) : ([String.fromCodePoint(point), other] as const)));
        }),
    );
});

const CASES = {
    none: ({ text, span }) => [{ source: span, text: span.slice(text) }],
    uppercase: (unit) => aligned(unit, CaseMapper.uppercaseWithCompiledData),
    lowercase: (unit) => aligned(unit, CaseMapper.lowercaseWithCompiledData),
    capitalize: ({ text, span, locale, capitals }) =>
        tile(
            text,
            span,
            capitals
                .filter(({ unit }) => span.contains(unit.start) && unit.end <= span.end)
                .flatMap(({ unit, word }) => {
                    const rest = Span.between(unit.end, Math.min(word.end, span.end));
                    const titled = CaseMapper.titlecaseSegmentWithOnlyCaseCompiledData(text.slice(unit.start, rest.end), locale, TITLECASE);
                    const cut = titled.length - rest.length;
                    return [
                        { source: unit, text: titled.slice(0, cut) },
                        { source: rest, text: titled.slice(cut) },
                    ];
                }),
        ),
    'math-auto': ({ text, span }) => [{ source: span, text: ItalicMappings.get(span.slice(text)) ?? span.slice(text) }],
} as const satisfies Record<CharacterStyle['transform']['case'], (unit: Unit) => readonly Piece[]>;

const COLLAPSES = {
    collapse: (run, before, after) => {
        const hasSpacedNeighbor = [before, after].some((character = '') => {
            const point = character.codePointAt(0) ?? 0;
            return !JOINED.has(EastAsianWidth.forChar(point)) || Script.forChar(point) === Script.Hangul;
        });
        return before === undefined || after === undefined || (run.includes('\n') && (!hasSpacedNeighbor || [before, after].includes('\u{200B}'))) ? '' : ' ';
    },
    'preserve-breaks': (run, before, after) => (run.includes('\n') || before === undefined || after === undefined ? run.replaceAll(/[^\n]/gv, '') : ' '),
    discard: () => '',
    preserve: (run) => run,
    'preserve-spaces': (run) => ' '.repeat(run.length),
    'break-spaces': (run) => run,
} as const satisfies Record<ParagraphStyle['whiteSpace']['collapse'], (run: string, before: string | undefined, after: string | undefined) => string>;

const POINTS = { fullWidth: () => widths(EAST_ASIAN_WIDTHS), fullSizeKana: () => KANA } as const satisfies Record<Exclude<keyof CharacterStyle['transform'], 'case'>, () => ReadonlyMap<string, string>>;

const TextTransform = {
    edit,
    collapse: (text: string, mode: ParagraphStyle['whiteSpace']['collapse']) => {
        const parts = Span.tile(text.split(SPACES).map((part) => ({ text: part })));
        return edit(parts.map(({ span, text: part }, index) => ({ source: span, text: index % 2 === 0 ? part : COLLAPSES[mode](part, [...(parts[index - 1]?.text ?? '')].at(-1), [...(parts[index + 1]?.text ?? '')][0]) })));
    },
    of: (text: string, runs: readonly { readonly span: Span; readonly style: Pick<CharacterStyle, 'transform'> & Partial<Pick<CharacterStyle, 'language' | 'numberingSystem'>> }[]) => {
        const units = Array.match(
            runs.map((run, index) => ({ ...run, joins: Option.exists(Array.get(runs, index - 1), (previous) => previous.span.end === run.span.start && previous.style.transform.case !== 'math-auto' && Equal.equals(Struct.pick(previous.style, SHARED), Struct.pick(run.style, SHARED))) })),
            { onEmpty: Array.empty, onNonEmpty: Array.groupWith((next) => next.joins) },
        ).map((group) => ({ span: Span.hull(Array.map(group, Struct.get('span'))), style: Array.headNonEmpty(group).style }));
        const capitals = units.some(({ style }) => style.transform.case === 'capitalize')
            ? Segmentation.words(
                  text,
                  runs.map(({ span, style: { language = Option.none() } }) => ({ span, language })),
              ).flatMap(({ span, kind }) =>
                  Option.toArray(Array.findFirst(kind === 'letter' ? Span.graphemes(text, span) : [], (unit) => LETTER.test(unit.slice(text))))
                      .filter((unit) => LOWERCASE.test(unit.slice(text)))
                      .map((unit) => ({ unit, word: span })),
              )
            : [];
        return edit(
            tile(
                text,
                Span.of(text),
                units.flatMap(({ span, style: { transform, language = Option.none(), numberingSystem = Option.none() } }) => {
                    const casePieces = CASES[transform.case]({ text, span, locale: Option.match(language, { onNone: () => Locale.unknown(), onSome: Locale.fromString }), capitals });
                    const maps = [
                        ...Struct.keys(POINTS)
                            .filter((key) => transform[key])
                            .map((key) => {
                                const points = POINTS[key]();
                                return (character: string) => points.get(character) ?? character;
                            }),
                        ...Option.toArray(numberingSystem).map((digits) => (character: string) => digits.format(character)),
                    ];
                    const remapped = (part: string) => [...part].map((character) => maps.reduce((current, map) => map(current), character)).join('');
                    return maps.length === 0
                        ? casePieces
                        : casePieces.flatMap((piece) => {
                              const mapped = remapped(piece.text);
                              return mapped.length === piece.text.length || piece.text.length !== piece.source.length
                                  ? [{ source: piece.source, text: mapped }]
                                  : Span.graphemes(piece.text).map((part) => ({ source: Span.between(piece.source.start + part.start, piece.source.start + part.end), text: remapped(part.slice(piece.text)) }));
                          });
                }),
            ),
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextTransform };
