import { platform } from 'node:process';
import { executor, Words } from '@rasm/nx/runtime';
import { Array, Cause, Console, Effect, Schema } from 'effect';
import { built } from '#/host-packages';

// --- [MODELS] --------------------------------------------------------------------------

const Install = Schema.Struct({ __unparsed__: Words }).annotate({
    title: 'Install',
    description: "Installs what the project's build wrote in the run's configuration where its host loads it: each package built for this platform through the host's own installer, or the unpacked build folder for a host loading one",
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Install, function* ({ __unparsed__: words }, context) {
    const { packages, folders } = yield* built(context, []);
    const loaded = [...packages.filter(({ host, foreign }) => host.install?.unpacked !== true && !foreign), ...folders.filter(({ host }) => host.install?.unpacked === true)].flatMap((found) => Array.fromNullishOr(found.host.install).map((install) => ({ found, install })));
    yield* Effect.forEach(loaded, ({ found, install: { platforms = [platform] } }) => (platforms.includes(platform) ? Effect.void : new Cause.UnknownError(platforms, `${found.at}: ${found.host.technology} installs on ${platforms.join(', ')}, and this machine runs ${platform}`)), { discard: true });
    yield* Array.match(loaded, {
        onEmpty: () => new Cause.NoSuchElementError(`${context.project.name}: build wrote nothing a host on this platform installs`),
        onNonEmpty: Effect.forEach(({ found, install }) => Effect.andThen(install.run(found, words), Console.log(`Installed ${found.at} through ${install.command}, which its host loads at its next start`)), { discard: true }),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute, Install };
