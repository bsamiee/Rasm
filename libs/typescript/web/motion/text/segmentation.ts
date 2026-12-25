import { Digits } from '@rasm/intl/digits';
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
        return new TextSegmentation({ text, locale, words: between.flatMap((words, index) => [...words, ...numerals.slice(index, index + 1)]) });
    };

    letters({ start, text, kind }: Word): readonly Span[] {
        return JOINED.test(text) && kind !== 'numeral' ? [{ start, text }] : cut(segmentersOf(this.locale).grapheme, text, start);
    }

    match(
        next: TextSegmentation,
        {
            unit = 'grapheme',
            numerals = 'roll',
            trend = 'value',
            turns = 0,
            maximumLetters = Infinity,
        }: { readonly unit?: 'grapheme' | 'word' | undefined; readonly numerals?: 'roll' | 'text' | undefined; readonly trend?: Trend | undefined; readonly turns?: number | undefined; readonly maximumLetters?: number | undefined } = {},
    ): { readonly after: readonly (Unit & { readonly from: Option.Option<Span> })[]; readonly left: readonly Unit[] } {
        const isRolled = (left: Word, right: Word) => numerals === 'roll' && left.kind === 'numeral' && right.kind === 'numeral';
        const { matches, gaps } = align(this.words.filter(isInked), next.words.filter(isInked), (left, right) => left.text === right.text || isRolled(left, right));
        const travelled = travel(
            gaps.flatMap(({ removed }) => removed),
            gaps.flatMap(({ added }) => added),
        );
        const moved = new Set(travelled.flat());
        const rest = gaps.map(({ removed, added }) => ({ removed: removed.filter((word) => !moved.has(word)), added: added.filter((word) => !moved.has(word)) }));
        const isShort = (words: readonly Word[]) => unit === 'grapheme' && Number.sumAll(words.map(({ text }) => text.length)) <= maximumLetters;
        const matchedLetters = rest.filter(({ removed, added }) => isShort(removed) && isShort(added)).flatMap(({ removed, added }) => likeness(lettersOf(this, removed), lettersOf(next, added)));
        const matchedWords = Array.appendAll(matches, travelled);
        const isEqual = ([from, to]: readonly [Span, Span]) => from.text === to.text;
        const changed = matchedWords.filter((pair) => !isEqual(pair));
        const wheels = roll(this, next, changed, { trend, turns });
        const splitWords = new Set([...changed.flat(), ...rest.filter(({ removed, added }) => isShort(removed) && isShort(added)).flatMap(({ removed, added }) => [...removed, ...added])]);
        const sources = new Map([...matchedWords.filter(isEqual), ...matchedLetters, ...wheels.flatMap(({ from, to }) => (from === undefined || to === undefined ? [] : [[from, to] as const]))].map(([from, to]) => [to.start, from]));
        const matchedStarts = new Set([...sources.values()].map(({ start }) => start));
        const unitsOf = (side: TextSegmentation, end: 'from' | 'to') => {
            const wheelAt = new Map(wheels.flatMap((wheel) => Array.fromNullishOr(wheel[end]).map(({ start }) => [start, wheel] as const)));
            return side.words
                .filter(isInked)
                .flatMap((word) => (splitWords.has(word) ? graphemesOf(side, word) : [word]))
                .map(({ start, text }) => ({ start, text, steps: wheelAt.get(start)?.steps ?? 0, faces: wheelAt.get(start)?.faces ?? DECIMAL_FACES }));
        };
        return { after: unitsOf(next, 'to').map((each) => ({ ...each, from: Option.fromUndefinedOr(sources.get(each.start)) })), left: unitsOf(this, 'from').filter(({ start }) => !matchedStarts.has(start)) };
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
            const localeSegmenters = { word: new Intl.Segmenter(locales, { granularity: 'word' }), grapheme: new Intl.Segmenter(locales, { granularity: 'grapheme' }), decimals: new Set(decimals.map(({ value }) => value)) };
            MutableHashMap.set(segmenters, locale, localeSegmenters);
            return localeSegmenters;
        }),
    );

const cut = (segmenter: Intl.Segmenter, text: string, start: number): readonly Span[] => Array.fromIterable(segmenter.segment(text)).map(({ segment, index }) => ({ start: start + index, text: segment }));

const graphemesOf = ({ locale }: TextSegmentation, { text, start }: Word) => cut(segmentersOf(locale).grapheme, text, start);

const kindOf = (text: string): Word['kind'] => KINDS.find(({ holds }) => holds.test(text))?.kind ?? 'space';

const wordsIn = (text: string, start: number, locale: string): readonly Word[] => cut(segmentersOf(locale).word, text, start).flatMap((word) => Array.mapAccum(word.text.split(HUMP), word.start, (index, part) => [index + part.length, { start: index, text: part, kind: kindOf(part) }])[1]);

const isInked = ({ kind }: Word) => kind !== 'space';

// --- [MATCHING]

const align = <A>(removed: readonly A[], added: readonly A[], isSame: (left: A, right: A) => boolean) => {
    const [, regions] = Array.mapAccum(TextDiff.diffWith(isSame)(removed, added), { from: 0, to: 0 }, ({ from, to }, { _tag, items: { length } }) => {
        const end = { from: from + (_tag === 'Insert' ? 0 : length), to: to + (_tag === 'Delete' ? 0 : length) };
        return [end, { isEqual: _tag === 'Equal', removed: removed.slice(from, end.from), added: added.slice(to, end.to) }];
    });
    const changed = Array.match(regions, { onEmpty: () => [], onNonEmpty: Array.groupWith((left, right) => !(left.isEqual || right.isEqual)) }).filter(([{ isEqual }]) => !isEqual);
    return { matches: regions.filter(({ isEqual }) => isEqual).flatMap((region) => Array.zip(region.removed, region.added)), gaps: changed.map((run) => ({ removed: run.flatMap((region) => region.removed), added: run.flatMap((region) => region.added) })) };
};

const travel = (removed: readonly Word[], added: readonly Word[]) => {
    const single = (words: readonly Word[]) =>
        Map.groupBy(
            words.filter(({ kind }) => kind !== 'mark'),
            ({ text }) => text,
        );
    const goals = single(added);
    return [...single(removed)].flatMap(([text, [from, ...others]]) => {
        const [to, ...further] = goals.get(text) ?? [];
        return from !== undefined && to !== undefined && others.length + further.length === 0 ? [[from, to] as const] : [];
    });
};

const lettersOf = (side: TextSegmentation, words: readonly Word[]) => words.flatMap((word) => graphemesOf(side, word).map((letter) => ({ ...letter, word }))).map((letter, index) => ({ ...letter, index }));

const likeness = (removed: ReturnType<typeof lettersOf>, added: ReturnType<typeof lettersOf>) => {
    const { matches } = align(removed, added, (left, right) => left.text === right.text);
    const isMajority = (count: number, left: number, right: number) => count * 2 >= Math.max(left, right);
    const sizes = Map.groupBy([...removed, ...added], ({ word }) => word);
    const sizeOf = (word: Word) => sizes.get(word)?.length ?? 0;
    const shared = Map.groupBy(matches, ([from, to]) => `${from.word.start}:${to.word.start}`);
    const matchedLetters = isMajority(matches.length, removed.length, added.length) ? matches : [...shared.values()].filter(([first, ...others]) => first !== undefined && isMajority(others.length + 1, sizeOf(first[0].word), sizeOf(first[1].word))).flat();
    const goals = new Map(matchedLetters);
    const joinedTo = (letters: typeof removed, { index, word }: (typeof removed)[number], step: number) =>
        Option.fromUndefinedOr(letters[index + step]).pipe(
            Option.filter((letter) => letter.word === word && JOINED.test(letter.text)),
            Option.getOrUndefined,
        );
    const isShaped = ([from, to]: (typeof matchedLetters)[number]) =>
        !JOINED.test(from.text) ||
        [-1, 1].every((step) => {
            const beside = joinedTo(removed, from, step);
            return joinedTo(added, to, step) === (beside === undefined ? undefined : goals.get(beside));
        });
    return matchedLetters.filter(isShaped);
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
    const digits = graphemesOf(side, numeral).map((letter) => {
        const offset = letter.start - start;
        const place = offset < point ? digitsIn(text.slice(offset + letter.text.length, point)) : -digitsIn(text.slice(point, offset + letter.text.length));
        return { ...letter, place: digitsIn(letter.text) > 0 ? place : place - 0.5, face: globalThis.Number(Digits.fold(letter.text)) };
    });
    return {
        letters: new Map(digits.map((letter) => [letter.place, letter])),
        upTo: (place: number) => globalThis.Number(Digits.fold(digits.flatMap((letter) => (globalThis.Number.isInteger(letter.place) && letter.place >= place ? [letter.text] : [])).join('')) || '0'),
        value: globalThis.Number(`${Digits.fold(text.slice(0, point).replaceAll(/\P{Nd}/gv, ''))}.${Digits.fold(text.slice(point + 1))}`),
    };
};

const roll = (before: TextSegmentation, after: TextSegmentation, numerals: readonly (readonly [Word, Word])[], { trend, turns }: { readonly trend: Trend; readonly turns: number }) => {
    const pairs = numerals.toSorted(([, left], [, right]) => left.start - right.start).map(([from, to]) => ({ from, to, previousPlaces: placesOf(before, from), nextPlaces: placesOf(after, to), isSexagesimal: after.text.at(to.start - 1) === ':' }));
    const [, directedPairs] = Array.mapAccum(pairs, { end: 0, direction: 0 }, (previous, numeral) => {
        const direction = /\s/v.test(after.text.slice(previous.end, numeral.to.start)) || previous.direction === 0 ? Math.sign(numeral.nextPlaces.value - numeral.previousPlaces.value) : previous.direction;
        return [
            { end: numeral.to.start + numeral.to.text.length, direction },
            { ...numeral, direction: { value: direction, up: 1, down: -1, nearest: 0 }[trend] },
        ];
    });
    return directedPairs.flatMap(({ previousPlaces, nextPlaces, direction, isSexagesimal }) =>
        [...new Set([...previousPlaces.letters.keys(), ...nextPlaces.letters.keys()])].flatMap((place) => {
            const from = previousPlaces.letters.get(place);
            const to = nextPlaces.letters.get(place);
            const old = from?.face ?? 0;
            const face = to?.face ?? 0;
            const faces = isSexagesimal && place === 1 && Math.max(old, face) < SEXAGESIMAL_TENS ? SEXAGESIMAL_TENS : DECIMAL_FACES;
            const forward = Number.remainder(face - old + faces, faces);
            const goesBack = direction < 0 || (direction === 0 && forward > faces / 2);
            const passed = Math.floor(Math.abs(nextPlaces.upTo(place) - previousPlaces.upTo(place)) / faces);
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
