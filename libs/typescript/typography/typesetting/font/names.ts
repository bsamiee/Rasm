import type { Face } from '@rasm/harfbuzz/face';
import { Locale } from '@rasm/icu/icu4x';
import { Array, BigDecimal, Data, Effect, Iterable, Option, Order, Predicate, pipe, Record, Schema, SchemaGetter, String, Struct } from 'effect';
import { Digest } from 'effect/crypto';
import { Tag } from '#/font/tag';
import { MacEncodings } from '#/generated/mac-encodings';

// --- [VALUES] --------------------------------------------------------------------------

const LEADING_ZERO = /^(?<sign>-?)0\./v;
const NON_ALPHANUMERIC = /[^0-9A-Za-z]/gv;
const UTF8_ENCODER = new TextEncoder();
const FIXED = 2 ** 16;
const POSTSCRIPT_LIMIT = 127;
const UNDETERMINED = Locale.unknown().language;
const UNICODE = 0;
const MACINTOSH = 1;
const WINDOWS = 3;
const WINDOWS_UNICODE = new Set([0, 1, 10]);
const MAC_SCRIPTS = new Map<number, keyof typeof MacEncodings>([
    [0, 'ROMAN'],
    [1, 'JAPANESE'],
    [2, 'CHINTRAD'],
    [3, 'KOREAN'],
    [6, 'GREEK'],
    [7, 'CYRILLIC'],
    [25, 'CHINSIMP'],
    [29, 'CENTEURO'],
    [35, 'TURKISH'],
    [37, 'ICELAND'],
]);
const ROMAN_LANGUAGES = new Map<number, keyof typeof MacEncodings>([[15, 'ICELAND'], [17, 'TURKISH'], [18, 'CROATIAN'], [37, 'ROMANIAN'], ...[24, 25, 26, 27, 28, 36, 38, 39, 40].map((language) => [language, 'CENTEURO'] as const)]);
const PAIRS = new Map<keyof typeof MacEncodings, TextDecoder>([
    ['JAPANESE', new TextDecoder('shift_jis')],
    ['CHINTRAD', new TextDecoder('big5')],
    ['KOREAN', new TextDecoder('euc-kr')],
    ['CHINSIMP', new TextDecoder('gbk')],
]);

// --- [TYPES] ---------------------------------------------------------------------------

type NameRecord = Record.ReadonlyRecord<'platformId' | 'encodingId' | 'languageId' | 'nameId', number> & { readonly data: Uint8Array };

class FontNames extends Data.Class<{ readonly strings: ReadonlyMap<number, ReadonlyMap<string, string>> }> {
    static readonly ids = { family: [16, 1], style: [17, 2], fullName: [4], version: [5], postscriptName: [6], prefix: [25] } as const satisfies Record.ReadonlyRecord<string, Array.NonEmptyReadonlyArray<number>>;
    static readonly formatCoordinate = (value: number) => {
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
        Schema.String.check(Schema.makeFilter((text) => Number.isFinite(Number(text)) && FontNames.formatCoordinate(Number(text)) === text, { expected: '16.16 coordinate in its shortest decimal spelling' })).pipe(
            Schema.decodeTo(Schema.Finite, { decode: SchemaGetter.Number(), encode: SchemaGetter.transform(FontNames.formatCoordinate) }),
        ),
        Tag,
    ]);
    static readonly Generated = Schema.TemplateLiteralParser([
        Schema.String.check(Schema.isPattern(/^[^_]+$/v)),
        '_',
        Schema.String.pipe(Schema.decodeTo(Schema.Array(FontNames.#Descriptor).check(Schema.isMinLength(1)), { decode: SchemaGetter.split({ separator: '_' }), encode: SchemaGetter.transform(Array.join('_')) })),
    ]).pipe(
        Schema.decodeTo(Schema.Struct({ prefix: Schema.String, variations: Schema.Record(Schema.String, Schema.Finite) }), {
            decode: SchemaGetter.transform(([prefix, , descriptors]) => ({ prefix, variations: Record.fromIterableWith(descriptors, ([value, tag]) => [tag, value]) })),
            encode: SchemaGetter.transform(({ prefix, variations }) => [prefix, '_', Record.collect(variations, (tag, value) => [value, tag] as const)] as const),
        }),
    );
    static readonly of = (handle: Face, records: readonly NameRecord[]) =>
        new FontNames({
            strings: new Map(
                Map.groupBy(
                    Array.sortWith(
                        records.flatMap((record) =>
                            Option.fromUndefinedOr(PLATFORMS.get(record.platformId)).pipe(
                                Option.flatMap((decoder) => decoder(record)),
                                Option.map((decode) => ({ id: record.nameId, mac: record.platformId === MACINTOSH, language: handle.getNameRecordLanguage(record.platformId, record.languageId) ?? UNDETERMINED, text: decode(record.data) })),
                                Option.filter(({ text }) => String.isNonEmpty(text)),
                                Option.toArray,
                            ),
                        ),
                        ({ language, mac }) => [language === UNDETERMINED, mac] as const,
                        Order.Tuple([Order.Boolean, Order.Boolean]),
                    ),
                    Struct.get('id'),
                )
                    .entries()
                    .map(([id, languageRecords]) => [id, new Map(Array.dedupeWith(languageRecords, (left, right) => left.language === right.language).map(({ language, text }) => [language, text] as const))] as const),
            ),
        });
    static readonly #subtags = Option.liftThrowable((language: string) => {
        const { language: primary, script, region } = new Intl.Locale(language).maximize();
        return [primary, script, region];
    });
    static readonly #closest = (languages: Iterable<string>, requestedLanguage: string) =>
        Option.flatMap(FontNames.#subtags(requestedLanguage), (subtags) =>
            pipe(
                Array.fromIterable(languages).flatMap((language) =>
                    FontNames.#subtags(language).pipe(
                        Option.map((own) => ({ language, shared: Array.takeWhile(Array.zip(own, subtags), ([left, right]) => left === right).length })),
                        Option.toArray,
                    ),
                ),
                Array.filter(({ shared }) => shared > 0),
                (matched) => (Array.isReadonlyArrayNonEmpty(matched) ? Option.some(Array.max(matched, Order.mapInput(Order.Number, Struct.get('shared'))).language) : Option.none()),
            ),
        );

    find(kind: keyof typeof FontNames.ids, language?: string) {
        return Array.findFirst(FontNames.ids[kind], (id) => this.findById(id, language));
    }
    findById(id: number | undefined, language?: string) {
        return Option.flatMapNullishOr(Option.fromUndefinedOr(id), (key) => this.strings.get(key)).pipe(
            Option.flatMap((byLanguage) => {
                const candidates = Iterable.map(Array.append(Array.fromNullishOr(language), 'en'), (requestedLanguage) => FontNames.#closest(byLanguage.keys(), requestedLanguage));
                return Option.firstSomeOf(candidates).pipe(
                    Option.orElse(() => Option.fromIterable(byLanguage.keys())),
                    Option.flatMapNullishOr((closest) => byLanguage.get(closest)),
                );
            }),
        );
    }
    prefix() {
        return Option.orElse(this.find('prefix'), () => this.find('family')).pipe(
            Option.map((prefix) => prefix.replaceAll(NON_ALPHANUMERIC, '')),
            Option.filter(String.isNonEmpty),
        );
    }
    namedInstance({ subfamilyNameId, postscriptNameId }: ReturnType<Face['namedInstances']>[number]) {
        return Effect.gen({ self: this }, function* () {
            const style = this.findById(subfamilyNameId);
            const ownName = this.findById(postscriptNameId);
            const postscriptName = yield* Option.match(ownName, { onSome: () => Effect.succeed(ownName), onNone: () => Option.match(style, { onNone: () => Effect.succeedNone, onSome: (styleName) => this.generated(styleName) }) });
            return { names: { postscriptName, fullName: Option.map(Option.all([this.find('family'), style]), Array.join(' ')), style }, keys: Array.getSomes([postscriptName, Option.map(Option.all([this.find('postscriptName'), Option.map(style, (styleName) => styleName.replaceAll(' ', '-'))]), Array.join('_'))]) };
        });
    }
    generated(style: string | Record.ReadonlyRecord<string, number>) {
        return Digest.Digest.use((digest) =>
            Option.flatMap(this.prefix(), (prefix) => Option.map(Predicate.isString(style) ? Option.some(`${prefix}-${style.replaceAll(NON_ALPHANUMERIC, '')}`) : Schema.encodeOption(FontNames.Generated)({ prefix, variations: style }), (name) => ({ prefix, name }))).pipe(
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const utf16 = (data: Uint8Array) => new TextDecoder('utf-16be').decode(data);
const MAC = Record.map(MacEncodings, ({ characters, leads }, script) => {
    const pairs = Option.fromUndefinedOr(PAIRS.get(script));
    return (data: Uint8Array) =>
        Array.mapAccum(data, Option.none<number>(), (lead, byte) =>
            Option.match(Option.all({ pairs, lead }), { onSome: ({ pairs: decoder, lead: first }) => [Option.none(), decoder.decode(Uint8Array.of(first, byte))] as const, onNone: () => (leads.has(byte) ? ([Option.some(byte), ''] as const) : ([Option.none(), characters.charAt(byte)] as const)) }),
        )[1].join('');
});
const PLATFORMS = new Map<number, (record: NameRecord) => Option.Option<(data: Uint8Array) => string>>([
    [UNICODE, () => Option.some(utf16)],
    [MACINTOSH, ({ encodingId, languageId }) => Option.map(Option.fromUndefinedOr(MAC_SCRIPTS.get(encodingId)), (script) => MAC[script === 'ROMAN' ? (ROMAN_LANGUAGES.get(languageId) ?? script) : script])],
    [WINDOWS, ({ encodingId }) => (WINDOWS_UNICODE.has(encodingId) ? Option.some(utf16) : Option.none())],
]);

// --- [EXPORTS] -------------------------------------------------------------------------

export { FontNames };
