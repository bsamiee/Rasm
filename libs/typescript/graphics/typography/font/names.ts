import { Array, BigDecimal, Data, Effect, Option, Order, Predicate, pipe, Record, Schema, SchemaGetter, String } from 'effect';
import { Digest } from 'effect/crypto';
import type { Face } from 'harfbuzzjs';
import type { Tables } from '#/font/tables';
import { Tag } from '#/font/tag';

// --- [CONSTANTS] -----------------------------------------------------------------------

const [LEADING_ZERO, NON_ALPHANUMERIC, UTF8_ENCODER] = [/^(?<sign>-?)0\./u, /[^A-Za-z0-9]/gu, new TextEncoder()] as const;
const FIXED = 2 ** 16;
const POSTSCRIPT_LIMIT = 127;
const ENGLISH = 'en';

// --- [MODELS] --------------------------------------------------------------------------

class Names extends Data.Class<{ readonly strings: ReadonlyMap<number, ReadonlyMap<string, string>> }> {
    static readonly ids = { family: [16, 1], style: [17, 2], fullName: [4], version: [5], postscriptName: [6], prefix: [25] } as const satisfies Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<number>>;
    static readonly spelled = (value: number) => {
        const unit = BigDecimal.fromNumberUnsafe(FIXED);
        const fixed = BigDecimal.fromNumberUnsafe(Math.round(value * FIXED));
        const exact = BigDecimal.divideUnsafe(fixed, unit);
        return Array.findFirst(Array.range(0, exact.scale), (scale) => Option.liftPredicate(BigDecimal.round(exact, { scale, mode: 'half-even' }), (decimal) => BigDecimal.equals(BigDecimal.round(BigDecimal.multiply(decimal, unit)), fixed))).pipe(
            Option.getOrElse(() => exact),
            BigDecimal.format,
            String.replace(LEADING_ZERO, '$<sign>.'),
        );
    };
    static readonly #Descriptor = Schema.TemplateLiteralParser([
        Schema.String.check(Schema.makeFilter((text) => Number.isFinite(Number(text)) && Names.spelled(Number(text)) === text, { expected: 'a 16.16 coordinate in its shortest decimal spelling' })).pipe(Schema.decodeTo(Schema.Finite, { decode: SchemaGetter.Number(), encode: SchemaGetter.transform(Names.spelled) })),
        Tag,
    ]).pipe(Schema.decodeTo(Schema.Tuple([Schema.String, Schema.Finite]), { decode: SchemaGetter.transform(([value, tag]) => [tag, value] as const), encode: SchemaGetter.transform(([tag, value]) => [value, tag] as const) }));
    static readonly Generated = Schema.TemplateLiteralParser([
        Schema.String.check(Schema.isPattern(/^[^_]+$/u)),
        '_',
        Schema.String.pipe(Schema.decodeTo(Schema.Array(Names.#Descriptor).check(Schema.isMinLength(1)), { decode: SchemaGetter.split({ separator: '_' }), encode: SchemaGetter.transform(Array.join('_')) })),
    ]).pipe(
        Schema.decodeTo(Schema.Struct({ prefix: Schema.String, variations: Schema.Record(Schema.String, Schema.Finite) }), {
            decode: SchemaGetter.transform(([prefix, , descriptors]) => ({ prefix, variations: Record.fromEntries(descriptors) })),
            encode: SchemaGetter.transform(({ prefix, variations }) => [prefix, '_', Record.toEntries(variations)] as const),
        }),
    );
    static readonly of = (handle: Face) =>
        new Names({
            strings: new Map(
                Map.groupBy(handle.listNames(), ({ nameId }) => nameId)
                    .entries()
                    .map(([id, entries]) => [id, new Map(entries.map(({ language }) => [language, handle.getName(id, language)] as const).filter(([, text]) => String.isNonEmpty(text)))] as const)
                    .filter(([, languages]) => languages.size > 0),
            ),
        });
    static readonly #subtags = Option.liftThrowable((language: string) => {
        const { language: primary, script, region } = new Intl.Locale(language).maximize();
        return [primary, script, region];
    });
    static readonly #closest = (stated: Iterable<string>, wanted: string) =>
        Option.flatMap(Names.#subtags(wanted), (subtags) =>
            pipe(
                Array.fromIterable(stated).flatMap((language) =>
                    Names.#subtags(language).pipe(
                        Option.map((own) => ({ language, shared: Array.takeWhile(Array.zip(own, subtags), ([left, right]) => left === right).length })),
                        Option.toArray,
                    ),
                ),
                Array.filter(({ shared }) => shared > 0),
                Array.sortWith(({ shared }) => shared, Order.flip(Order.Number)),
                Array.head,
                Option.map(({ language }) => language),
            ),
        );

    find(kind: keyof typeof Names.ids, language?: string) {
        return Array.findFirst(Names.ids[kind], (id) => this.findById(id, language));
    }
    findById(id: number | undefined, language: string = ENGLISH) {
        return Option.flatMapNullishOr(Option.fromUndefinedOr(id), (key) => this.strings.get(key)).pipe(
            Option.flatMap((byLanguage) => Option.firstSomeOf([Names.#closest(byLanguage.keys(), language), Names.#closest(byLanguage.keys(), ENGLISH), Option.fromIterable(byLanguage.keys())]).pipe(Option.flatMapNullishOr((chosen) => byLanguage.get(chosen)))),
        );
    }
    prefix() {
        return Option.orElse(this.find('prefix'), () => this.find('family')).pipe(
            Option.map((prefix) => prefix.replaceAll(NON_ALPHANUMERIC, '')),
            Option.filter(String.isNonEmpty),
        );
    }
    namedInstance({ subfamilyNameId, postscriptNameId }: typeof Tables.NamedInstance.Type) {
        return Effect.gen({ self: this }, function* () {
            const style = this.findById(subfamilyNameId);
            const stated = Option.flatMap(postscriptNameId, (id) => this.findById(id));
            const postscriptName = yield* Option.match(stated, { onSome: () => Effect.succeed(stated), onNone: () => Option.match(style, { onNone: () => Effect.succeedNone, onSome: (given) => this.generated(given) }) });
            return {
                names: { postscriptName, fullName: Option.map(Option.all([this.find('family'), style]), Array.join(' ')), style },
                keys: Array.getSomes([postscriptName, Option.map(Option.all([this.find('postscriptName'), Option.map(style, (given) => given.replaceAll(' ', '-'))]), Array.join('_'))]),
            };
        });
    }
    generated(style: string | Record.ReadonlyRecord<string, number>) {
        return Digest.Digest.use((digest) =>
            Option.flatMap(this.prefix(), (prefix) => Option.map(Predicate.isString(style) ? Option.some(`${prefix}-${style.replaceAll(NON_ALPHANUMERIC, '')}`) : Schema.encodeOption(Names.Generated)({ prefix, variations: style }), (name) => ({ prefix, name }))).pipe(
                Option.map(({ prefix, name }) =>
                    name.length > POSTSCRIPT_LIMIT
                        ? digest.digestHex(Digest.sha1, UTF8_ENCODER.encode(name)).pipe(
                              Effect.map((hex) => `-${hex}...`),
                              Effect.map((tail) => `${prefix.slice(0, POSTSCRIPT_LIMIT - tail.length)}${tail}`),
                          )
                        : Effect.succeed(name),
                ),
                Effect.transposeOption,
            ),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Names };
