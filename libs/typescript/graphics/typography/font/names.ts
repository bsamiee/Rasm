import { Array, Data, Effect, Number, Option, Order, pipe, Record, Schema, SchemaGetter, String } from 'effect';
import { Digest } from 'effect/crypto';
import type { Face } from 'harfbuzzjs';
import type { Tables } from '#/font/tables';
import { Tag } from '#/font/tag';

// --- [CONSTANTS] -----------------------------------------------------------------------

const [LEADING_ZERO, NON_ALPHANUMERIC, UTF8_ENCODER] = [/^(?<sign>-?)0\./u, /[^A-Za-z0-9]/gu, new TextEncoder()] as const;
const POSTSCRIPT_LIMIT = 127;
const ENGLISH = 'en';

// --- [MODELS] --------------------------------------------------------------------------

class Names extends Data.Class<{ readonly strings: ReadonlyMap<number, ReadonlyMap<string, string>> }> {
    static readonly ids = { family: { typographicFamily: 16, family: 1 }, style: { typographicSubfamily: 17, subfamily: 2 }, fullName: { fullName: 4 }, version: { version: 5 }, postscriptName: { postscriptName: 6 }, prefix: { variationsPrefix: 25 } } as const satisfies Record.ReadonlyRecord<
        string,
        Record.ReadonlyRecord<string, number>
    >;
    static readonly spelled = (value: number) => {
        const fixed = Math.round(value * 2 ** 16);
        const shortest = Array.findFirst(Array.range(0, 16), (places) => Option.liftPredicate(Number.round(value, places), (rounded) => Math.round(rounded * 2 ** 16) === fixed));
        return `${Option.getOrElse(shortest, () => value)}`.replace(LEADING_ZERO, '$<sign>.');
    };
    static readonly Descriptor = Schema.TemplateLiteralParser([Schema.String.check(Schema.isStringFinite()).pipe(Schema.decodeTo(Schema.Finite, { decode: SchemaGetter.Number(), encode: SchemaGetter.transform(Names.spelled) })), Tag]).pipe(
        Schema.decodeTo(Schema.Tuple([Schema.String, Schema.Finite]), { decode: SchemaGetter.transform(([value, tag]) => [tag, value] as const), encode: SchemaGetter.transform(([tag, value]) => [value, tag] as const) }),
    );
    static readonly Generated = Schema.TemplateLiteralParser([Schema.String.check(Schema.isPattern(/^[^_]+$/u)), '_', Schema.String.pipe(Schema.decodeTo(Schema.Array(Names.Descriptor), { decode: SchemaGetter.split({ separator: '_' }), encode: SchemaGetter.transform(Array.join('_')) }))]).pipe(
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
        return Array.findFirst(Record.values<string, number>(Names.ids[kind]), (id) => this.findById(id, language));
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
        const style = this.findById(subfamilyNameId);
        const postscriptName = Option.firstSomeOf([Option.flatMap(postscriptNameId, (id) => this.findById(id)), Option.map(Option.all([this.prefix(), Option.map(style, (given) => given.replaceAll(NON_ALPHANUMERIC, ''))]), Array.join('-'))]);
        return {
            names: { postscriptName, fullName: Option.map(Option.all([this.find('family'), style]), Array.join(' ')), style },
            keys: Array.getSomes([postscriptName, Option.map(Option.all([this.find('postscriptName'), Option.map(style, (given) => given.replaceAll(' ', '-'))]), Array.join('_'))]),
        };
    }
    generated(variations: Record.ReadonlyRecord<string, number>) {
        return Digest.Digest.use((digest) =>
            Option.flatMap(this.prefix(), (prefix) => Option.map(Schema.encodeOption(Names.Generated)({ prefix, variations }), (name) => ({ prefix, name }))).pipe(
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
