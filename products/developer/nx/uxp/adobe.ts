import { homedir } from 'node:os';
import { platform } from 'node:process';
import { Array, Config, Effect, Path, Record } from 'effect';
import { UxpError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const adobeFolder = Effect.suspend(() => {
    const bases: Record.ReadonlyRecord<string, Effect.Effect<readonly string[], Config.ConfigError>> = { darwin: Effect.sync(() => [homedir(), 'Library', 'Application Support']), win32: Effect.map(Config.String('APPDATA'), Array.of) };
    return Effect.fromOption(Record.get(bases, platform)).pipe(
        Effect.mapError(UxpError.of({ _tag: 'Unsupported', platform, supported: Record.keys(bases).join(', ') }, 'per-user Adobe folder')),
        Effect.flatten,
        Effect.zipWith(Path.Path, (segments, path) => path.join(...segments, 'Adobe')),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { adobeFolder };
