import { CodePointMapData8, type DataProvider, LineBreak, LineBreakStrictness, LineBreakWordOption, LineSegmenter, Locale, LocaleFallbacker, LocaleFallbackPriority, WordSegmenter } from '@rasm/icu/icu4x';
import { Array, Data, Effect, Equal, Function, Iterable, Option, Order, Predicate, Record, Struct } from 'effect';
import { createHyphenator } from 'justif/hyphenate/liang';
import { languages } from '#/generated/languages';
import { ParagraphStyle } from '#/style/paragraph';
import { ScriptRun } from '#/text/script-run';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const COMPLEX = new Set(CodePointMapData8.createLineBreak().iterRangesForValue(LineBreak.ComplexContext.toIntegerValue()));
const FALLBACK = new LocaleFallbacker().forConfig({ priority: LocaleFallbackPriority.Language });
const KINDS = { letter: /[\p{Alphabetic}--\p{M}]/v, number: /\p{Nd}/v } as const;
const MANDATORY = new Set([LineBreak.MandatoryBreak, LineBreak.CarriageReturn, LineBreak.LineFeed, LineBreak.NextLine]);
const PATTERNS = new Map<string, (typeof languages)[keyof typeof languages]>(Record.toEntries(languages));
const SOFT_HYPHEN = '\u{AD}';
const UNCOUNTED = /[\p{Mn}\p{P}]/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Tagged = { readonly span: Span; readonly language: Option.Option<string> };
type Word = { readonly span: Span; readonly kind: keyof typeof KINDS };

type Break = Data.TaggedEnum<{ Mandatory: { readonly offset: number }; Opportunity: { readonly offset: number }; Hyphenation: { readonly offset: number; readonly explicit: boolean } }>;
const Break = Data.taggedEnum<Break>();

class Segmentation extends Data.Class<{ readonly text: string; readonly words: readonly Word[]; readonly breaks: readonly Break[] }> {
    static readonly Break = Break;

    static readonly of = Effect.fn('Segmentation.of')(function* (text: string, { language = [], style }: { readonly language?: string | readonly { readonly span: Span; readonly language: string | undefined }[]; readonly style?: Parameters<typeof ParagraphStyle.of>[0] } = {}) {
        const { lineBreak, hyphens, hyphenateLimitChars } = ParagraphStyle.of(style);
        const tagged = Predicate.isString(language) ? [{ span: Span.of(text), language: Option.some(language) }] : language.map((run) => ({ span: run.span, language: Option.fromUndefinedOr(run.language) }));
        const complex = Iterator.from(text).some((character) => COMPLEX.has(character.codePointAt(0) ?? 0));
        const dictionaries = complex ? Option.some((yield* Effect.promise(() => import('@rasm/icu/dictionaries'))).dictionaries) : Option.none();
        const words = Segmentation.words(text, tagged, dictionaries);
        const options = { strictness: LineBreakStrictness[lineBreak.strictness], wordOption: LineBreakWordOption[lineBreak.words] };
        const divides = options.strictness !== LineBreakStrictness.Anywhere && options.wordOption !== LineBreakWordOption.BreakAll;
        const opportunities = owned(tagged, (own) => {
            const locale = own.pipe(Option.map(Locale.fromString), Option.getOrNull);
            const segmenter = Option.match(dictionaries, { onNone: () => LineSegmenter.dictionaryWithOptions(locale, options), onSome: (provider) => LineSegmenter.dictionaryWithOptionsAndProvider(provider, locale, options) });
            return Array.fromIterable(segmenter.segment(text)).filter((offset) => offset > 0);
        }).flatMap((offset): readonly Break[] => {
            const soft = divides && text[offset - 1] === SOFT_HYPHEN;
            const between = soft ? Break.Hyphenation({ offset, explicit: true }) : Break.Opportunity({ offset });
            const forced = offset === text.length || MANDATORY.has(LineBreak.forChar(text.charCodeAt(offset - 1)));
            const candidate = forced ? Break.Mandatory({ offset }) : between;
            return candidate._tag === 'Hyphenation' && hyphens === 'none' ? [] : [candidate];
        });
        const loading = hyphens === 'auto' && divides ? tagged.flatMap(({ span, language: own }) => own.pipe(Option.flatMap(patternsOf), Option.toArray).map((load) => ({ span, load }))) : [];
        const hyphenators = yield* Effect.forEach(loading, ({ span, load }) => Effect.map(Effect.promise(load), ({ default: patterns }) => ({ span, hyphenate: HYPHENATOR(patterns) })), { concurrency: 'unbounded' });
        const located = LOCATED(words);
        const divisible = (hyphenators.length === 0 ? [] : ScriptRun.of(text)).filter(({ spacing }) => spacing === 'other').flatMap(({ span }) => located.overlapping(span).flatMap((word) => (word.kind === 'letter' && !word.span.slice(text).includes(SOFT_HYPHEN) ? [word.span.clip(span)] : [])));
        const points = hyphenators.flatMap(({ span, hyphenate }) =>
            divisible
                .filter((word) => span.contains(word.start))
                .flatMap((word) => {
                    const [composed, ends] = Array.mapAccum(Span.graphemes(text, word), '', (prefix, grapheme) => {
                        const next = `${prefix}${grapheme.slice(text).normalize('NFC')}`;
                        return [next, [next.length, grapheme.end] as const] as const;
                    });
                    const source = new Map(ends);
                    const [, starts] = Array.mapAccum(hyphenate(composed), 0, (start, fragment) => [start + fragment.length, start] as const);
                    return starts.flatMap((start) => Array.fromNullishOr(source.get(start))).map((offset) => Break.Hyphenation({ offset, explicit: false }));
                }),
        );
        const whole = new Segmentation({ text, words, breaks: Array.sortWith([...opportunities, ...points], Struct.get('offset'), Order.Number) });
        const counted = (span: Span) => Iterable.countBy(span.slice(text), (character) => !UNCOUNTED.test(character));
        const allowed = (offset: number) => {
            const word = whole.expandToWords(Span.between(offset, offset));
            const sides = { word, before: Span.between(word.start, offset), after: Span.between(offset, word.end) };
            return Record.every(hyphenateLimitChars, (limit, side) => !Option.exists(limit, (least) => counted(sides[side]) < least));
        };
        return new Segmentation({ ...whole, breaks: whole.breaks.filter((point) => point._tag !== 'Hyphenation' || allowed(point.offset)) });
    });

    static readonly words = (text: string, tagged: readonly Tagged[], dictionaries: Option.Option<DataProvider> = Option.none()): readonly Word[] => {
        const ends = owned(tagged, (language) => {
            const locale = Option.match(language, { onNone: Locale.unknown, onSome: Locale.fromString });
            return [WordSegmenter.createDictionaryWithContentLocale(locale), ...Option.toArray(dictionaries).map((provider) => WordSegmenter.createDictionaryWithContentLocaleAndProvider(provider, locale))].flatMap((segmenter) => Array.fromIterable(segmenter.segment(text)));
        });
        return Array.window(Array.dedupeAdjacent(ends.toSorted(Order.Number)), 2).flatMap(([start, end]) => {
            const word = text.slice(start, end);
            const kind = Struct.keys(KINDS).find((name) => KINDS[name].test(word));
            return kind === undefined ? [] : [{ span: Span.between(start, end), kind }];
        });
    };

    slice(span: Span) {
        return new Segmentation({ text: this.text, words: this.wordsIn(span), breaks: this.breaks.filter(({ offset }) => span.start < offset && offset <= span.end) });
    }

    scripts(span?: Span) {
        return ScriptRun.of(this.text, span);
    }

    overlapping(span: Span): readonly Word[] {
        return LOCATED(this.words).overlapping(span);
    }

    wordsIn(span: Span): readonly Word[] {
        return this.overlapping(span).map((word) => ({ ...word, span: word.span.clip(span) }));
    }

    expandToWords(span: Span): Span {
        const located = LOCATED(this.words);
        const words = span.length === 0 ? Option.toArray(located.at(span.start)) : located.overlapping(span);
        return Span.hull([span, ...words.map(Struct.get('span'))]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const HYPHENATOR = Function.memoize(createHyphenator);
const LOCATED = Function.memoize(Span.locate<Word>);

const owned = (tagged: readonly Tagged[], segment: (language: Option.Option<string>) => readonly number[]): readonly number[] => {
    const owners = Span.locate(tagged);
    return Array.dedupe([Option.none<string>(), ...tagged.map(Struct.get('language'))]).flatMap((language) => segment(language).filter((offset) => Equal.equals(Option.flatMap(owners.at(offset - 1), Struct.get('language')), language)));
};

const patternsOf = (tag: string) => {
    const locale = new Intl.Locale(tag);
    const maximized = locale.maximize();
    const fallbacks = [tag, maximized.baseName].values().flatMap((name) => Iterator.from(FALLBACK.fallbackForLocale(Locale.fromString(name))).map(String));
    const byScript = Array.fromNullishOr(maximized.script).map((script) => new Intl.Locale('mul', { script }).toString());
    return Option.fromIterable(Iterator.concat([locale.toString()], fallbacks, byScript).flatMap((name) => Array.fromNullishOr(PATTERNS.get(name))));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Segmentation };
