import { Digits } from '@rasm/format/digits';
import { Array, Data, MutableHashMap, Number, Option, pipe, TextDiff } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const NUMERAL = /(?<![\p{L}\p{Nd}_][,.]?)\p{Nd}+(?:[',.\u{66B}\u{66C}\u{2019}]\p{Nd}+|[\u{A0}\u{2009}\u{202F}]\p{Nd}{3}(?!\p{Nd}))*/gv;

const HUMP = /(?<=[\p{Ll}\p{Nd}])(?=\p{Lu})|(?<=\p{Lu})(?=\p{Lu}\p{Ll})|(?<=[._])|(?=[._])/v;

const JOINED = /[[\p{Script=Adlam}\p{Script=Arabic}\p{Script=Hanifi_Rohingya}\p{Script=Khmer}\p{Script=Mandaic}\p{Script=Mongolian}\p{Script=Myanmar}\p{Script=Nko}\p{Script=Syriac}\p{Script=Tibetan}]--\p{Nd}]/v;

const KINDS = [
    { kind: 'word', holds: /[\p{L}\p{N}]/v },
    { kind: 'mark', holds: /\S/v },
] as const;

const DIGIT = /\p{Nd}/gv;

const DECIMAL_FACES = 10;

const SEXAGESIMAL_TENS = 6;

// --- [TYPES] ---------------------------------------------------------------------------

type Span = { readonly start: number; readonly text: string };

type Word = Span & { readonly kind: 'mark' | 'numeral' | 'space' | 'word' };

type Unit = Span & { readonly steps: number; readonly faces: number };

type Trend = 'down' | 'nearest' | 'up' | 'value';

class TextSegmentation extends Data.Class<{ readonly text: string; readonly locale: string; readonly words: readonly Word[] }> {
    static readonly of = (text: string, locale = ''): TextSegmentation => {
        const numerals = [...text.matchAll(NUMERAL)].map(({ 0: numeral, index }) => ({ start: index, text: numeral, kind: 'numeral' }) as const);
        const ends = [0, ...numerals.map(({ start, text: numeral }) => start + numeral.length)];
        const between = Array.zip(ends, [...numerals.map(({ start }) => start), text.length]).map(([start, end]) => wordsIn(text.slice(start, end), start, locale));
        return new TextSegmentation({ text, locale, words: between.flatMap((words, at) => [...words, ...numerals.slice(at, at + 1)]) });
    };

    letters({ start, text, kind }: Word): readonly Span[] {
        return JOINED.test(text) && kind !== 'numeral' ? [{ start, text }] : cut(segmentersOf(this.locale).grapheme, text, start);
    }

    match(
        next: TextSegmentation,
        { unit = 'grapheme', numerals = 'roll', trend = 'value', turns = 0, reach = Infinity }: { readonly unit?: 'grapheme' | 'word' | undefined; readonly numerals?: 'roll' | 'text' | undefined; readonly trend?: Trend | undefined; readonly turns?: number | undefined; readonly reach?: number | undefined } = {},
    ): { readonly after: readonly (Unit & { readonly from: Option.Option<Span> })[]; readonly left: readonly Unit[] } {
        const isRolled = (left: Word, right: Word) => numerals === 'roll' && left.kind === 'numeral' && right.kind === 'numeral';
        const { kept, gaps } = align(this.words.filter(isInked), next.words.filter(isInked), (left, right) => left.text === right.text || isRolled(left, right));
        const travelled = travel(
            gaps.flatMap(({ olds }) => olds),
            gaps.flatMap(({ news }) => news),
        );
        const moved = new Set(travelled.flat());
        const rest = gaps.map(({ olds, news }) => ({ olds: olds.filter((word) => !moved.has(word)), news: news.filter((word) => !moved.has(word)) }));
        const isShort = (words: readonly Word[]) => unit === 'grapheme' && Number.sumAll(words.map(({ text }) => text.length)) <= reach;
        const alike = rest.filter(({ olds, news }) => isShort(olds) && isShort(news)).flatMap(({ olds, news }) => likeness(lettersOf(this, olds), lettersOf(next, news)));
        const paired = Array.appendAll(kept, travelled);
        const isEqual = ([from, to]: readonly [Span, Span]) => from.text === to.text;
        const changed = paired.filter((pair) => !isEqual(pair));
        const wheels = roll(this, next, changed, { trend, turns });
        const fine = new Set([...changed.flat(), ...rest.filter(({ olds, news }) => isShort(olds) && isShort(news)).flatMap(({ olds, news }) => [...olds, ...news])]);
        const sources = new Map([...paired.filter(isEqual), ...alike, ...wheels.flatMap(({ from, to }) => (from === undefined || to === undefined ? [] : [[from, to] as const]))].map(([from, to]) => [to.start, from]));
        const held = new Set([...sources.values()].map(({ start }) => start));
        const unitsOf = (side: TextSegmentation, end: 'from' | 'to') => {
            const wheelAt = new Map(wheels.flatMap((wheel) => Array.fromNullishOr(wheel[end]).map(({ start }) => [start, wheel] as const)));
            return side.words
                .filter(isInked)
                .flatMap((word) => (fine.has(word) ? graphemesOf(side, word) : [word]))
                .map(({ start, text }) => ({ start, text, steps: wheelAt.get(start)?.steps ?? 0, faces: wheelAt.get(start)?.faces ?? DECIMAL_FACES }));
        };
        return { after: unitsOf(next, 'to').map((each) => ({ ...each, from: Option.fromUndefinedOr(sources.get(each.start)) })), left: unitsOf(this, 'from').filter(({ start }) => !held.has(start)) };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CUTTING]

const segmenters = MutableHashMap.empty<string, { readonly word: Intl.Segmenter; readonly grapheme: Intl.Segmenter; readonly decimals: ReadonlySet<string> }>();

const segmentersOf = (locale: string) =>
    MutableHashMap.get(segmenters, locale).pipe(
        Option.getOrElse(() => {
            const locales = pipe(
                locale,
                Option.liftThrowable((requested: string) => (requested === '' ? [] : Intl.getCanonicalLocales(requested))),
                Option.getOrElse(() => []),
            );
            const decimals = [{}, { numberingSystem: 'latn' }].flatMap((options) => new Intl.NumberFormat(locales, options).formatToParts(0.1).filter(({ type }) => type === 'decimal'));
            const made = { word: new Intl.Segmenter(locales, { granularity: 'word' }), grapheme: new Intl.Segmenter(locales, { granularity: 'grapheme' }), decimals: new Set(decimals.map(({ value }) => value)) };
            MutableHashMap.set(segmenters, locale, made);
            return made;
        }),
    );

const cut = (segmenter: Intl.Segmenter, text: string, start: number): readonly Span[] => Array.fromIterable(segmenter.segment(text)).map(({ segment, index }) => ({ start: start + index, text: segment }));

const graphemesOf = ({ locale }: TextSegmentation, { text, start }: Word) => cut(segmentersOf(locale).grapheme, text, start);

const kindOf = (text: string): Word['kind'] => KINDS.find(({ holds }) => holds.test(text))?.kind ?? 'space';

const wordsIn = (text: string, start: number, locale: string): readonly Word[] => cut(segmentersOf(locale).word, text, start).flatMap((word) => Array.mapAccum(word.text.split(HUMP), word.start, (at, part) => [at + part.length, { start: at, text: part, kind: kindOf(part) }])[1]);

const isInked = ({ kind }: Word) => kind !== 'space';

// --- [MATCHING]

const align = <A>(olds: readonly A[], news: readonly A[], isSame: (left: A, right: A) => boolean) => {
    const [, regions] = Array.mapAccum(TextDiff.diffWith(isSame)(olds, news), { from: 0, to: 0 }, ({ from, to }, { _tag, items: { length } }) => {
        const end = { from: from + (_tag === 'Insert' ? 0 : length), to: to + (_tag === 'Delete' ? 0 : length) };
        return [end, { isKept: _tag === 'Equal', olds: olds.slice(from, end.from), news: news.slice(to, end.to) }];
    });
    const changed = Array.match(regions, { onEmpty: () => [], onNonEmpty: Array.groupWith((left, right) => !(left.isKept || right.isKept)) }).filter(([{ isKept }]) => !isKept);
    return { kept: regions.filter(({ isKept }) => isKept).flatMap((region) => Array.zip(region.olds, region.news)), gaps: changed.map((run) => ({ olds: run.flatMap((region) => region.olds), news: run.flatMap((region) => region.news) })) };
};

const travel = (olds: readonly Word[], news: readonly Word[]) => {
    const single = (words: readonly Word[]) =>
        Map.groupBy(
            words.filter(({ kind }) => kind !== 'mark'),
            ({ text }) => text,
        );
    const goals = single(news);
    return [...single(olds)].flatMap(([text, [from, ...others]]) => {
        const [to, ...further] = goals.get(text) ?? [];
        return from !== undefined && to !== undefined && others.length + further.length === 0 ? [[from, to] as const] : [];
    });
};

const lettersOf = (side: TextSegmentation, words: readonly Word[]) => words.flatMap((word) => graphemesOf(side, word).map((letter) => ({ ...letter, word }))).map((letter, at) => ({ ...letter, at }));

const likeness = (olds: ReturnType<typeof lettersOf>, news: ReturnType<typeof lettersOf>) => {
    const { kept } = align(olds, news, (left, right) => left.text === right.text);
    const isMajority = (count: number, left: number, right: number) => count * 2 >= Math.max(left, right);
    const sizes = Map.groupBy([...olds, ...news], ({ word }) => word);
    const sizeOf = (word: Word) => sizes.get(word)?.length ?? 0;
    const shared = Map.groupBy(kept, ([from, to]) => `${from.word.start}:${to.word.start}`);
    const alike = isMajority(kept.length, olds.length, news.length) ? kept : [...shared.values()].filter(([first, ...others]) => first !== undefined && isMajority(others.length + 1, sizeOf(first[0].word), sizeOf(first[1].word))).flat();
    const goals = new Map(alike);
    const joinedTo = (letters: typeof olds, { at, word }: (typeof olds)[number], step: number) =>
        Option.fromUndefinedOr(letters[at + step]).pipe(
            Option.filter((letter) => letter.word === word && JOINED.test(letter.text)),
            Option.getOrUndefined,
        );
    const isShaped = ([from, to]: (typeof alike)[number]) =>
        !JOINED.test(from.text) ||
        [-1, 1].every((step) => {
            const beside = joinedTo(olds, from, step);
            return joinedTo(news, to, step) === (beside === undefined ? undefined : goals.get(beside));
        });
    return alike.filter(isShaped);
};

// --- [NUMERALS]

const digitsIn = (text: string) => text.match(DIGIT)?.length ?? 0;

const pointOf = (numeral: string, decimals: ReadonlySet<string>) => {
    const separators = [...numeral.matchAll(/\P{Nd}/gv)];
    const last = separators.at(-1);
    const isDecimal = last !== undefined && separators.filter(([separator]) => separator === last[0]).length === 1 && (separators.length > 1 || decimals.has(last[0]) || digitsIn(numeral.slice(last.index)) !== 3);
    return isDecimal ? last.index : numeral.length;
};

const placesOf = (side: TextSegmentation, numeral: Word) => {
    const { text, start } = numeral;
    const point = pointOf(text, segmentersOf(side.locale).decimals);
    const placed = graphemesOf(side, numeral).map((letter) => {
        const at = letter.start - start;
        const place = at < point ? digitsIn(text.slice(at + letter.text.length, point)) : -digitsIn(text.slice(point, at + letter.text.length));
        return { ...letter, place: digitsIn(letter.text) > 0 ? place : place - 0.5, face: globalThis.Number(Digits.fold(letter.text)) };
    });
    return {
        at: new Map(placed.map((letter) => [letter.place, letter])),
        upTo: (place: number) => globalThis.Number(Digits.fold(placed.flatMap((letter) => (globalThis.Number.isInteger(letter.place) && letter.place >= place ? [letter.text] : [])).join('')) || '0'),
        value: globalThis.Number(`${Digits.fold(text.slice(0, point).replaceAll(/\P{Nd}/gv, ''))}.${Digits.fold(text.slice(point + 1))}`),
    };
};

const roll = (before: TextSegmentation, after: TextSegmentation, numerals: readonly (readonly [Word, Word])[], { trend, turns }: { readonly trend: Trend; readonly turns: number }) => {
    const compared = numerals.toSorted(([, left], [, right]) => left.start - right.start).map(([from, to]) => ({ from, to, olds: placesOf(before, from), news: placesOf(after, to), isSexagesimal: after.text.at(to.start - 1) === ':' }));
    const [, directed] = Array.mapAccum(compared, { end: 0, direction: 0 }, (previous, numeral) => {
        const direction = /\s/v.test(after.text.slice(previous.end, numeral.to.start)) || previous.direction === 0 ? Math.sign(numeral.news.value - numeral.olds.value) : previous.direction;
        return [
            { end: numeral.to.start + numeral.to.text.length, direction },
            { ...numeral, direction: { value: direction, up: 1, down: -1, nearest: 0 }[trend] },
        ];
    });
    return directed.flatMap(({ olds, news, direction, isSexagesimal }) =>
        [...new Set([...olds.at.keys(), ...news.at.keys()])].flatMap((place) => {
            const from = olds.at.get(place);
            const to = news.at.get(place);
            const old = from?.face ?? 0;
            const face = to?.face ?? 0;
            const faces = isSexagesimal && place === 1 && Math.max(old, face) < SEXAGESIMAL_TENS ? SEXAGESIMAL_TENS : DECIMAL_FACES;
            const forward = Number.remainder(face - old + faces, faces);
            const goesBack = direction < 0 || (direction === 0 && forward > faces / 2);
            const passed = Math.floor(Math.abs(news.upTo(place) - olds.upTo(place)) / faces);
            const wheel = { from, to, faces, steps: (goesBack && forward > 0 ? forward - faces : forward) + direction * faces * Math.min(turns, passed) };
            const separator = { ...wheel, steps: 0 };
            const crossed =
                from?.text === to?.text
                    ? [separator]
                    : [
                          { ...separator, to: undefined },
                          { ...separator, from: undefined },
                      ];
            return globalThis.Number.isInteger(place) ? [wheel] : crossed;
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextSegmentation };
