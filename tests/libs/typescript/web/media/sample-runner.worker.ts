import { DecodedImage } from '@rasm/web-media/ingest/decoded-image';
import { serveIngest } from '@rasm/web-media/ingest/serve';
import { Effect, Layer } from 'effect';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

Effect.runFork(
    Effect.promise(() =>
        navigator.locks.request('sample-runner', { mode: 'shared' }, () => {
            serveIngest(Layer.succeed(DecodedImage.Encoders, { 'image/jxl': Effect.succeed(() => Promise.resolve(Uint8Array.of(7).buffer)) }));
            return Promise.withResolvers<never>().promise;
        }),
    ),
);
