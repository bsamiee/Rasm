import { Array, Data, Effect, Number, Option, Order, Record, Schema, SchemaGetter, String } from 'effect';
import { Digest } from 'effect/crypto';
import type { Face } from 'harfbuzzjs';
import type { Tables } from '#/font/tables';
import { Tag } from '#/font/tag';

// --- [CONSTANTS] -----------------------------------------------------------------------

const [LEADING_ZERO, NON_ALPHANUMERIC, UTF8_ENCODER] = [/^(?<sign>-?)0\./u, /[^A-Za-z0-9]/gu, new TextEncoder()] as const;
const POSTSCRIPT_LIMIT = 127;

// --- [MODELS] --------------------------------------------------------------------------

class Names extends Data.Class<{ readonly strings: ReadonlyMap<number, string> }> {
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
                Array.sortWith(handle.listNames(), ({ language }) => language !== 'en', Order.Boolean)
                    .map(({ nameId, language }) => [nameId, handle.getName(nameId, language)] as const)
                    .filter(([, text]) => String.isNonEmpty(text))
                    .toReversed(),
            ),
        });

    find(kind: keyof typeof Names.ids) {
        return Array.findFirst(Record.values<string, number>(Names.ids[kind]), (id) => this.findById(id));
    }
    findById(id: number | undefined) {
        return Option.flatMapNullishOr(Option.fromUndefinedOr(id), (key) => this.strings.get(key));
    }
    prefix() {
        return Option.orElse(this.find('prefix'), () => this.find('family')).pipe(
            Option.map((prefix) => prefix.replaceAll(NON_ALPHANUMERIC, '')),
            Option.filter(String.isNonEmpty),
        );
    }
    namedInstance({ nameID, postscriptNameID }: Tables['fvar']['instance'][number]) {
        const style = this.findById(nameID);
        const postscriptName = Option.firstSomeOf([Option.flatMap(postscriptNameID, (id) => this.findById(id)), Option.map(Option.all([this.prefix(), Option.map(style, (given) => given.replaceAll(NON_ALPHANUMERIC, ''))]), Array.join('-'))]);
        return {
            names: { postscriptName, fullName: Option.map(Option.all([this.find('family'), style]), Array.join(' ')), style },
            keys: Array.getSomes([postscriptName, Option.map(Option.all([this.find('postscriptName'), Option.map(style, (given) => given.replaceAll(' ', '-'))]), Array.join('_'))]),
        };
    }
    generated(variations: Record.ReadonlyRecord<string, number>) {
        return Option.flatMap(this.prefix(), (prefix) => Option.map(Schema.encodeOption(Names.Generated)({ prefix, variations }), (name) => ({ prefix, name }))).pipe(
            Option.match({
                onNone: () => Effect.succeedNone,
                onSome: ({ prefix, name }) =>
                    name.length > POSTSCRIPT_LIMIT
                        ? Digest.Digest.use((digest) => digest.digestHex(Digest.sha1, UTF8_ENCODER.encode(name))).pipe(
                              Effect.map((hex) => `-${hex}...`),
                              Effect.map((tail) => Option.some(`${prefix.slice(0, POSTSCRIPT_LIMIT - tail.length)}${tail}`)),
                          )
                        : Effect.succeedSome(name),
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Names };
