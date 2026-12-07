import { Array, Data, Effect, Number, Option, Order, Record, Schema, SchemaGetter } from 'effect';
import { Digest } from 'effect/crypto';
import type { Face, NameEntry } from 'harfbuzzjs';
import type { Tables } from '#/font/tables';
import { Tag } from '#/font/tag';

// --- [CONSTANTS] -----------------------------------------------------------------------

const [LEADING_ZERO, NON_ALPHANUMERIC, UTF8_ENCODER] = [/^(?<sign>-?)0\./u, /[^A-Za-z0-9]/gu, new TextEncoder()] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Names extends Data.Class<{ readonly handle: Face; readonly entries: readonly NameEntry[] }> {
    static readonly ids = { family: { typographicFamily: 16, family: 1 }, style: { typographicSubfamily: 17, subfamily: 2 }, fullName: { fullName: 4 }, version: { version: 5 }, postscriptName: { postscriptName: 6 }, prefix: { variationsPrefix: 25 } } as const satisfies Record.ReadonlyRecord<
        string,
        Record.ReadonlyRecord<string, number>
    >;
    static readonly spelled = (value: number) => {
        const fixed = Math.round(value * 2 ** 16);
        const shortest = Array.findFirst(Array.range(0, 16), (places) => Option.liftPredicate(Number.round(value, places), (rounded) => Math.round(rounded * 2 ** 16) === fixed));
        return String(Option.getOrElse(shortest, () => value)).replace(LEADING_ZERO, '$<sign>.');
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
    static readonly of = (handle: Face) => new Names({ handle, entries: Array.sortWith(handle.listNames(), ({ language }) => language !== 'en', Order.Boolean) });

    find(kind: keyof typeof Names.ids) {
        return Array.findFirst(Record.values<string, number>(Names.ids[kind]), (id) => this.findById(id));
    }
    findById(id: number | undefined) {
        return Array.findFirst(this.entries, ({ nameId, language }) => (nameId === id ? Schema.decodeOption(Schema.NonEmptyString)(this.handle.getName(nameId, language)) : Option.none()));
    }
    get prefix() {
        return Option.orElse(this.find('prefix'), () => Option.map(this.find('family'), (family) => family.replaceAll(NON_ALPHANUMERIC, '')));
    }
    namedInstance({ nameID, postscriptNameID }: Tables['fvar']['instance'][number]) {
        const style = this.findById(nameID);
        const postscriptName = Option.firstSomeOf([Option.flatMap(postscriptNameID, (id) => this.findById(id)), Option.map(Option.all([this.prefix, Option.map(style, (given) => given.replaceAll(NON_ALPHANUMERIC, ''))]), Array.join('-'))]);
        return {
            names: { postscriptName, fullName: Option.map(Option.all([this.find('family'), style]), Array.join(' ')), style },
            keys: Array.getSomes([postscriptName, Option.map(Option.all([this.find('postscriptName'), Option.map(style, (given) => given.replaceAll(' ', '-'))]), Array.join('_'))]),
        };
    }
    generated(variations: Record.ReadonlyRecord<string, number>) {
        return Option.flatMap(this.prefix, (prefix) => Option.map(Schema.encodeOption(Names.Generated)({ prefix, variations }), (name) => ({ prefix, name }))).pipe(
            Option.match({
                onNone: () => Effect.succeedNone,
                onSome: ({ prefix, name }) => (name.length > 127 ? Digest.Digest.use((digest) => digest.digestHex(Digest.sha1, UTF8_ENCODER.encode(name))).pipe(Effect.map((hex) => Option.some(`${prefix.slice(0, 83)}-${hex}...`))) : Effect.succeedSome(name)),
            }),
        );
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Names };
