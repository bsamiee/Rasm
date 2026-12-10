import { assert, describe, it } from '@effect/vitest';
import { CoreFoundation } from '@rasm/darwin/frameworks/core-foundation';
import { Vision } from '@rasm/darwin/frameworks/vision';
import { VisionRecognizer } from '@rasm/darwin/frameworks/vision-recognizer';
import { Host } from '@rasm/darwin/host';
import { UnifiedLog } from '@rasm/darwin/telemetry/unified-log';
import { Recognition } from '@rasm/pdf/ocr/recognition';
import { Recognizer } from '@rasm/pdf/ocr/recognizer';
import { SystemLog } from '@rasm/telemetry/logs/system';
import { Effect, Layer, Option, Result } from 'effect';
import { SecureRandom } from 'effect/crypto';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BITMAP = { data: new Uint8ClampedArray(64 * 64 * 4).fill(255), width: 64, height: 64, resolution: { x: 72, y: 72 } } as const;
const ENGLISH = new Intl.Locale('en-US');
const UNSUPPORTED = new Intl.Locale('tlh');

// --- [COMPOSITION] ---------------------------------------------------------------------

const DarwinLayer = Layer.mergeAll(Host.layer, CoreFoundation.layer, UnifiedLog, Vision.layer, VisionRecognizer({ request: 'Documents' })).pipe(Layer.provide(SecureRandom.layerWebCrypto));

describe('@rasm/darwin', () => {
    it.layer(DarwinLayer)('exercises DarwinExports FFI surface', (suite) => {
        suite.effect('reads host low power mode and pressure', () =>
            Effect.gen(function* () {
                const host = yield* Host;
                const lowPowerMode = yield* host.lowPowerMode;
                const pressure = yield* host.pressure;
                assert.isBoolean(lowPowerMode);
                assert.isBoolean(pressure.lowPowerMode);
            }),
        );

        suite.effect('round-trips signed and unsigned 64-bit CFNumber values', () =>
            Effect.gen(function* () {
                const cf = yield* CoreFoundation;
                using stack = new DisposableStack();
                const values = [-(1n << 63n), 0n, 42n, (1n << 63n) - 1n, 1n << 63n, (1n << 64n) - 1n] as const;
                const refs = yield* Effect.forEach(values, (value) => Effect.fromResult(cf.createValue(value, stack)));
                assert.deepStrictEqual(
                    refs.map((ref) => Option.getOrUndefined(cf.readValue(ref))),
                    [-(1n << 63n), 0, 42, (1n << 63n) - 1n, 1n << 63n, (1n << 64n) - 1n],
                );
                assert.isTrue(Result.isFailure(cf.createValue(1n << 64n, stack)));
            }),
        );

        suite.effect('opens unified log handles, writes entries, and rejects NUL subsystems', () =>
            Effect.gen(function* () {
                const systemLog = yield* SystemLog;
                const write = yield* systemLog.open('com.rasm.darwin.tests');
                write('suite', 'Info', () => 'rasm darwin unified log smoke');
                const rejected = yield* Effect.flip(systemLog.open('com.rasm\0invalid'));
                assert.strictEqual(rejected.reason._tag, 'BadArgument');
            }),
        );

        suite.effect('recognizes empty bitmaps and propagates Vision errors', () =>
            Effect.gen(function* () {
                const vision = yield* Vision;
                const lines = yield* vision.recognizeText(BITMAP, { languages: [ENGLISH], words: [], level: 'Fast' });
                const document = yield* vision.recognizeDocument(BITMAP, { languages: [ENGLISH], words: [] });
                assert.deepStrictEqual(lines, []);
                assert.deepStrictEqual(document, { blocks: [] });
                const badShape = yield* Effect.flip(vision.recognizeText({ data: new Uint8ClampedArray(4), width: 2, height: 2 }, { languages: [ENGLISH], words: [], level: 'Fast' }));
                assert.strictEqual(badShape.reason._tag, 'BadArgument');
                const emptyExtent = yield* Effect.flip(vision.recognizeText({ data: new Uint8ClampedArray(0), width: 0, height: 0 }, { languages: [ENGLISH], words: [], level: 'Fast' }));
                assert.strictEqual(emptyExtent.reason._tag, 'BadArgument');
                const badLocale = yield* Effect.flip(vision.recognizeDocument(BITMAP, { languages: [UNSUPPORTED], words: [] }));
                assert.strictEqual(badLocale.reason._tag, 'BadArgument');
            }),
        );

        suite.effect('integrates VisionRecognizer with @rasm/pdf Recognizer', () =>
            Effect.gen(function* () {
                const recognizer = yield* Recognizer;
                const recognition = yield* recognizer.recognize(BITMAP, { languages: [ENGLISH] });
                assert.deepStrictEqual(recognition, new Recognition({ width: 64, height: 64, rotation: 0, blocks: [] }));
                const unsupported = yield* Effect.flip(recognizer.recognize(BITMAP, { languages: [UNSUPPORTED] }));
                assert.strictEqual(unsupported.reason._tag, 'Unsupported');
            }),
        );
    });
});
