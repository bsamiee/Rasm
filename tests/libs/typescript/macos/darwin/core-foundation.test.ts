import { Buffer } from 'node:buffer';
import { execFileSync } from 'node:child_process';
import { assert, layer, vi } from '@effect/vitest';
import { CoreFoundation } from '@rasm/darwin/core-foundation';
import { Ffi } from '@rasm/darwin/ffi';
import type { PropertyList } from '@rasm/darwin/property-list';
import { Config, ConfigProvider, DateTime, Effect, Layer, Option, Predicate, Record, Result, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePointer = Schema.decodeUnknownSync(Schema.BigInt);

// --- [FIXTURES] ------------------------------------------------------------------------

const DOMAIN = 'org.example.demo';
const XML = Buffer.from(`<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>title</key><string>日本語 &amp; 🌱</string>
<key>measurements</key><array><integer>-257</integer><real>0.125</real><true/><false/></array>
<key>nested</key><dict><key>timestamp</key><date>1970-01-01T00:00:01Z</date>
<key>payload</key><data>AID/</data><key>empty</key><data></data></dict>
</dict></plist>`);

const preferring = Effect.fnUntraced(function* (held: Record.ReadonlyRecord<string, PropertyList>) {
    const { functions, createValue, readValue } = yield* Ffi;
    const given = (value: PropertyList) => {
        using stack = new DisposableStack();
        return functions.CFRetain(Result.getOrThrow(createValue(value, stack)));
    };
    const isAsked = (application: unknown) => Option.contains(readValue(decodePointer(application)), DOMAIN);
    vi.spyOn(functions, 'CFPreferencesCopyKeyList').mockImplementation((application) => (isAsked(application) ? given(Record.keys(held)) : 0n));
    vi.spyOn(functions, 'CFPreferencesCopyAppValue').mockImplementation((name, application) =>
        readValue(decodePointer(name)).pipe(
            Option.filter(Predicate.isString),
            Option.filter(() => isAsked(application)),
            Option.flatMap((key) => Record.get(held, key)),
            Option.match({ onNone: () => 0n, onSome: given }),
        ),
    );
    return yield* CoreFoundation.useSync((cf) => cf.preferences(DOMAIN));
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.mergeAll(CoreFoundation.layer, Ffi.layer))('CoreFoundation', (suite) => {
    suite.effect(
        'decodes every XML property list type',
        Effect.fnUntraced(function* () {
            const cf = yield* CoreFoundation;
            assert.deepStrictEqual(yield* cf.decodePropertyList(XML), { title: '日本語 & 🌱', measurements: [-257, 0.125, true, false], nested: { timestamp: DateTime.makeUnsafe(1000), payload: Buffer.from([0, 128, 255]), empty: Buffer.alloc(0) } });
        }),
    );

    suite.effect.each([
        { text: '-9223372036854775808', value: -9_223_372_036_854_775_808n },
        { text: '-9007199254740992', value: -9_007_199_254_740_992n },
        { text: '-9007199254740991', value: -9_007_199_254_740_991 },
        { text: '9007199254740991', value: 9_007_199_254_740_991 },
        { text: '9007199254740992', value: 9_007_199_254_740_992n },
        { text: '9223372036854775808', value: 9_223_372_036_854_775_808n },
        { text: '18446744073709551615', value: 18_446_744_073_709_551_615n },
    ])(
        'reads and writes the integer $text without rounding',
        Effect.fnUntraced(function* ({ text, value }) {
            const cf = yield* CoreFoundation;
            const element = `<integer>${text}</integer>`;
            assert.strictEqual(yield* cf.decodePropertyList(Buffer.from(`<plist version="1.0">${element}</plist>`)), value);
            assert.include((yield* cf.encodePropertyList(value)).toString(), element);
        }),
    );

    suite.effect.each([
        { format: 'kCFPropertyListBinaryFormat_v1_0', signature: 'bplist00' },
        { format: 'kCFPropertyListXMLFormat_v1_0', signature: '<?xml' },
    ] as const)(
        'writes $format that plutil reads as a property list',
        Effect.fnUntraced(function* ({ format, signature }) {
            const cf = yield* CoreFoundation;
            const value = { title: '日本語 🌱', list: [false, -19, 2.625, { empty: [] }], data: Buffer.from([128, 255, 0]), timestamp: DateTime.makeUnsafe(978_307_201_000) };
            const encoded = yield* cf.encodePropertyList(value, format);
            assert.strictEqual(encoded.subarray(0, signature.length).toString(), signature);
            const title = yield* Effect.sync(() => execFileSync('/usr/bin/plutil', ['-extract', 'title', 'raw', '-n', '--', '-'], { input: encoded, encoding: 'utf-8' }));
            assert.strictEqual(title, value.title);
            assert.deepStrictEqual(yield* cf.decodePropertyList(encoded), value);
        }),
    );

    suite.effect.each([
        { name: 'empty bytes', bytes: Buffer.alloc(0) },
        { name: 'a key without a value', bytes: Buffer.from('<plist><dict><key>unpaired</key></dict></plist>') },
    ])(
        'refuses a property list of $name as InvalidData',
        Effect.fnUntraced(function* ({ bytes }) {
            const cf = yield* CoreFoundation;
            assert.strictEqual((yield* Effect.flip(cf.decodePropertyList(bytes))).reason._tag, 'InvalidData');
        }),
    );

    suite.effect(
        'writes XML where no format is stated',
        Effect.fnUntraced(function* () {
            const encoded = yield* CoreFoundation.use((cf) => cf.encodePropertyList({ title: 'demo' }));
            assert.strictEqual(encoded.subarray(0, 5).toString(), '<?xml');
        }),
    );

    suite.effect(
        'decodes a property list into the schema it is given and writes it back',
        Effect.fnUntraced(function* () {
            const Settings = CoreFoundation.fromPropertyList(Schema.Struct({ title: Schema.String, retries: Schema.optionalKey(Schema.Int) }), 'kCFPropertyListBinaryFormat_v1_0');
            const encoded = yield* Schema.encodeEffect(Settings)({ title: 'demo', retries: 3 });
            assert.strictEqual(Buffer.from(encoded.subarray(0, 8)).toString(), 'bplist00');
            assert.deepStrictEqual(yield* Schema.decodeEffect(Settings)(encoded), { title: 'demo', retries: 3 });
            const refused = yield* CoreFoundation.use((cf) => cf.encodePropertyList({ title: 7 })).pipe(Effect.flatMap(Schema.decodeEffect(Settings)), Effect.flip);
            assert.strictEqual(refused._tag, 'SchemaError');
        }),
    );

    suite.effect(
        'reads the longest dotted key before a value nested in a shorter one',
        Effect.fnUntraced(function* () {
            const provider = yield* preferring({ 'network.tls': { ports: [443, 8443] }, network: { timeout: 9, tls: { ports: [80] } } });
            const settings = Config.all({ ports: Config.schema(Schema.Array(Schema.Int), ['network', 'tls', 'ports']), timeout: Config.schema(Schema.Int, ['network', 'timeout']), absent: Config.option(Config.schema(Schema.String, ['network', 'missing'])) });
            assert.deepStrictEqual(yield* settings.pipe(Effect.provideService(ConfigProvider.ConfigProvider, provider)), { ports: [443, 8443], timeout: 9, absent: Option.none() });
        }),
    );

    suite.effect(
        'reads a whole record of settings, those below its dotted keys included',
        Effect.fnUntraced(function* () {
            const provider = yield* preferring({ 'server.host': 'localhost', 'server.tls.port': 443, server: { retries: 3 }, token: Uint8Array.of(0, 255), other: 1 });
            const Server = Schema.Struct({ host: Schema.String, retries: Schema.FiniteFromString, tls: Schema.Record(Schema.String, Schema.FiniteFromString) });
            const settings = Config.all({ server: Config.schema(Server, 'server'), token: Config.schema(Schema.Uint8ArrayFromBase64, 'token') });
            assert.deepStrictEqual(yield* settings.pipe(Effect.provideService(ConfigProvider.ConfigProvider, provider)), { server: { host: 'localhost', retries: 3, tls: { port: 443 } }, token: Uint8Array.of(0, 255) });
            assert.deepStrictEqual(yield* provider.load(['server']), ConfigProvider.makeRecord(new Set(['retries', 'host', 'tls'])));
        }),
    );
});
