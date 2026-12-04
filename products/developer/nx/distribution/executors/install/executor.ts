import { platform } from 'node:process';
import { executor } from '@rasm/nx/runtime';
import { Cause, Console, Effect, Schema } from 'effect';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Schema.Struct({}).annotate({ description: 'Installs packages built for this platform, or the unpacked build where its host loads one' }), function* ({ __unparsed__: words }, context) {
    const loaded = yield* find(context, ({ host: { install }, packed, foreign }) => (foreign === true || packed === (install?.unpacked === true) ? undefined : install));
    yield* Effect.forEach(loaded, ([{ at, host }, { platforms = [platform] }]) => (platforms.includes(platform) ? Effect.void : new Cause.UnknownError(platforms, `${at}: ${host.technology} installs on ${platforms.join(', ')}, not ${platform}`)), { discard: true });
    yield* Effect.forEach(loaded, ([found, { command, run }]) => Effect.andThen(run(found, words), Console.log(`installed: ${found.at} through ${command}`)), { discard: true });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
