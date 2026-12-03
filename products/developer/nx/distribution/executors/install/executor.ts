import { platform } from 'node:process';
import { executor, UnparsedArguments } from '@rasm/nx/runtime';
import { Cause, Console, Effect, Schema } from 'effect';
import { find } from '#/host-packages';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({ __unparsed__: UnparsedArguments }).annotate({
        title: 'Install',
        description: "Installs what the project's build wrote in the run's configuration where its host loads it: each package built for this platform through the host's own installer, or the unpacked build folder for a host loading one",
    }),
    function* ({ __unparsed__: words }, context) {
        const loaded = yield* find(context, ({ host: { install }, packed, foreign }) => (foreign === true || packed === (install?.unpacked === true) ? undefined : install));
        yield* Effect.forEach(loaded, ([{ at, host }, { platforms = [platform] }]) => (platforms.includes(platform) ? Effect.void : new Cause.UnknownError(platforms, `${at}: ${host.technology} installs on ${platforms.join(', ')}, and this machine runs ${platform}`)), { discard: true });
        yield* Effect.forEach(loaded, ([found, { command, run }]) => Effect.andThen(run(found, words), Console.log(`Installed ${found.at} through ${command}, which its host loads at its next start`)), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
