import { assert, it as test, layer, vi } from '@effect/vitest';
import { MediaAsset } from '@rasm/web-media/asset';
import { MediaConversion } from '@rasm/web-media/ingest/media-conversion';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { Ladder } from '@rasm/web-media/ladder';
import { WebMediaMetadata } from '@rasm/web-media/metadata';
import { Array, Effect, Function, Option, Stream } from 'effect';
import { Mp3OutputFormat, WebMOutputFormat } from 'mediabunny';
import { sampleMedia } from '#/sample-media.browser';
import { samplePicture } from '#/sample-picture.browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const options = { ladder: Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 160, maximum: 160 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/jxl', quality: 0.9 }] }), metadata: 'skip' } as const;

// --- [TESTS] ---------------------------------------------------------------------------

test.live(
    'starts one worker of the caller for calls at once, none before them, and ends it once idle',
    Effect.fnUntraced(function* () {
        const spawn = vi.fn<() => Worker>(() => new Worker(new URL('../sample-runner.worker.ts', import.meta.url), { type: 'module' }));
        const { ingest } = yield* IngestWorker.make({ spawn, timeToLive: '50 millis' });
        const answer = ingest((yield* samplePicture(200, 100, [])).file, options);
        const before = spawn.mock.calls.length;
        const answers = yield* Effect.all(Array.replicate(answer, 3), { concurrency: 'unbounded' });
        const written = yield* Effect.forEach(answers, ({ encoded }) =>
            Effect.forEach(encoded, ({ rendition, blob }) =>
                Effect.map(
                    Effect.promise(() => blob.bytes()),
                    (bytes) => [rendition.mime, rendition.width, ...bytes],
                ),
            ),
        );
        const during = spawn.mock.calls.length;
        yield* Effect.promise(() => navigator.locks.request('sample-runner', Function.constVoid));
        yield* answer;

        assert.deepStrictEqual(written, Array.replicate([['image/jxl', 160, 7]], 3));
        assert.deepStrictEqual([before, during, spawn.mock.calls.length], [0, 1, 2]);
    }),
);

test.live.each([
    {
        fault: 'the page refuses to start one',
        spawn: () => {
            throw new DOMException('Script of another origin', 'SecurityError');
        },
    },
    { fault: 'its script does not load', spawn: () => new Worker(URL.createObjectURL(new Blob()).slice(0, -1), { type: 'module' }) },
])(
    'answers that no worker can be had where $fault',
    Effect.fnUntraced(function* ({ spawn }) {
        const { ingest } = yield* IngestWorker.make({ spawn });
        const refused = yield* Effect.flip(ingest((yield* samplePicture(8, 4, [])).file, options));

        assert.deepInclude(refused, { reason: { _tag: 'Unavailable' }, subject: 'picture.png' });
    }),
);

layer(IngestWorker.layer(), { excludeTestServices: true })('ingest worker', (it) => {
    it.effect(
        'returns a photo with a smaller rendition in a format no canvas writes',
        Effect.fnUntraced(function* () {
            const { ingest } = yield* IngestWorker;
            const { asset, encoded } = yield* ingest((yield* samplePicture(1600, 1200, [])).file, options);

            assert.deepInclude(asset, { kind: 'image', mime: 'image/png', width: 1600, height: 1200 });
            assert.deepStrictEqual(
                encoded.map(({ rendition, blob }) => [rendition.width, rendition.height, rendition.mime, blob.type]),
                [[160, 120, 'image/jxl', 'image/jxl']],
            );
        }),
    );

    it.effect(
        'adds what ExifTool alone reads to the tags of a song, and keeps a file it cannot write',
        Effect.fnUntraced(function* () {
            const { ingest } = yield* IngestWorker;
            const song = yield* sampleMedia(new Mp3OutputFormat(), { tags: { title: 'Courtyard', raw: { TCOP: 'Studio' } } });
            const { asset, file } = yield* ingest(song, { ...options, metadata: 'strip' });

            assert.deepInclude(asset, { kind: 'audio', metadata: WebMediaMetadata.make({ title: 'Courtyard', copyright: 'Studio' }) });
            assert.deepStrictEqual(yield* Effect.promise(() => file.bytes()), yield* Effect.promise(() => song.bytes()));
        }),
    );

    it.effect.each([
        { metadata: undefined, city: false, described: { copyright: 'Studio' } },
        { metadata: 'keep', city: true, described: { copyright: 'Studio' } },
        { metadata: 'skip', city: true, described: undefined },
    ] as const)(
        'answers a photo without a type with one, and with its city or not, for metadata $metadata',
        Effect.fnUntraced(function* ({ metadata, city, described }) {
            const { ingest, writeMetadata } = yield* IngestWorker;
            const tagged = yield* writeMetadata((yield* samplePicture(8, 4, [])).file, { City: 'Isfahan', Copyright: 'Studio' });
            const { asset, file } = yield* ingest(new File([tagged], 'court.png'), { ...options, metadata });
            const text = yield* Effect.promise(() => file.text());

            assert.deepStrictEqual([file.name, file.type, asset.mime, asset.metadata], ['court.png', 'image/png', 'image/png', described && WebMediaMetadata.make(described)]);
            assert.deepStrictEqual([text.includes('Isfahan'), text.includes('Studio')], [city, true]);
        }),
    );

    it.effect(
        'pictures a model by the still its caller draws',
        Effect.fnUntraced(function* () {
            const { ingest } = yield* IngestWorker;
            const { asset } = yield* ingest(new File(['glTF'], 'pavilion.glb'), { ...options, renderModel: ({ type }) => Effect.map(Effect.orDie(samplePicture(320, type === 'model/gltf-binary' ? 160 : 320, [])), ({ file }) => file) });
            const { mime, poster } = yield* Effect.fromOption(Option.liftPredicate(asset, MediaAsset.guards.model));

            assert.deepStrictEqual([mime, poster.map(({ width, height }) => [width, height])], ['model/gltf-binary', [[160, 80]]]);
        }),
    );

    it.effect(
        'streams the files of a conversion back',
        Effect.fnUntraced(function* () {
            const { convert } = yield* IngestWorker;
            const events = yield* Stream.runCollect(convert(yield* sampleMedia(new WebMOutputFormat()), MediaConversion.make({ target: { _tag: 'File', mime: 'video/mp4', width: 32 } })));

            assert.deepStrictEqual(
                events.filter(MediaConversion.Event.guards.Written).map(({ file, isRoot }) => [file.name, isRoot]),
                [['sample.mp4', true]],
            );
        }),
    );

    it.effect(
        'carries a refusal back with its reason and subject',
        Effect.fnUntraced(function* () {
            const { ingest } = yield* IngestWorker;
            const refused = yield* Effect.flip(ingest(new File(['text'], 'sheet.pdf', { type: 'application/pdf' }), options));

            assert.deepInclude(refused, { reason: { _tag: 'Unsupported' }, subject: 'sheet.pdf' });
        }),
    );
});
