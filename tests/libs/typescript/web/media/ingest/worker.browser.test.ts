import { assert, layer } from '@effect/vitest';
import { Conversion } from '@rasm/web-media/ingest/conversion';
import { IngestWorker } from '@rasm/web-media/ingest/worker';
import { WebMediaMetadata } from '@rasm/web-media/metadata';
import { Rendition } from '@rasm/web-media/rendition';
import { Effect, Stream } from 'effect';
import { Mp3OutputFormat, WebMOutputFormat } from 'mediabunny';
import { sampleMedia } from '#/sample-media';
import { samplePicture } from '#/sample-picture';

// --- [FIXTURES] ------------------------------------------------------------------------

const options = { ladder: Rendition.Ladder.make({ widths: { _tag: 'Layout', slots: [{ minimum: 160, maximum: 160 }], density: { minimum: 1, maximum: 1 } }, formats: [{ mime: 'image/jxl', quality: 0.9 }] }) } as const;

// --- [TESTS] ---------------------------------------------------------------------------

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
        'adds what ExifTool alone reads to the tags of a song',
        Effect.fnUntraced(function* () {
            const { ingest } = yield* IngestWorker;
            const { asset } = yield* ingest(yield* sampleMedia(new Mp3OutputFormat(), { tags: { title: 'Courtyard', raw: { TCOP: 'Studio' } } }), { ...options, metadata: true });

            assert.deepInclude(asset, { kind: 'audio', metadata: WebMediaMetadata.make({ title: 'Courtyard', copyright: 'Studio' }) });
        }),
    );

    it.effect(
        'streams the files of a conversion back',
        Effect.fnUntraced(function* () {
            const { convert } = yield* IngestWorker;
            const events = yield* Stream.runCollect(convert(yield* sampleMedia(new WebMOutputFormat()), Conversion.make({ target: { _tag: 'File', mime: 'video/mp4', width: 32 } })));

            assert.deepStrictEqual(
                events.filter(Conversion.Event.guards.Written).map(({ file, isRoot }) => [file.name, isRoot]),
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
