import { join } from 'node:path/posix';
import process from 'node:process';
import { Config, Effect, Record, type Redacted } from 'effect';
import { HttpStatus } from 'effect/http';
import { WebApp } from '#/app';

// --- [CONSTANTS] -----------------------------------------------------------------------

const MOUNT = '/data';

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveMachineBinding = (app: WebApp, mode: keyof typeof WebApp.modes, binding: WebApp['env'][string], variable: string) =>
    WebApp.Binding.$match(binding, {
        sqlite: () => Effect.succeedSome(join(MOUNT, variable, 'database.sqlite')),
        bucket: () => Effect.succeedSome(app.resource(mode, variable)),
        postgres: () => Effect.asSome(Config.Redacted(variable)),
        secret: () => Effect.asSome(Config.Redacted(variable)),
        text: () => Effect.succeedNone,
        json: () => Effect.succeedNone,
    });

// --- [COMPOSITION] ---------------------------------------------------------------------

const deployMachine = Effect.fn('deployMachine')(function* ({ app, mode, port, bundle }: { readonly app: WebApp; readonly mode: keyof typeof WebApp.modes; readonly port: number; readonly bundle: string }) {
    const { kept } = WebApp.modes[mode];
    const variables = yield* Effect.all(
        Record.map(app.env, (binding, variable) => resolveMachineBinding(app, mode, binding, variable)),
        { concurrency: 'unbounded' },
    );
    const volumes = Record.collect(Record.filter(app.env, WebApp.Binding.$is('sqlite')), (variable) => ({ name: app.resource(mode, variable), target: join(MOUNT, variable), kept }));
    const release = `${process.release.name}-${process.version}-linux`;
    const releaseBase = process.release.sourceUrl ?? `https://nodejs.org/download/release/${process.version}/`;
    const archives = Record.collect({ amd64: 'x64', arm64: 'arm64' }, (platform, arch) => `FROM scratch AS ${platform}\nADD --unpack=true ${new URL(`${release}-${arch}.tar.xz`, releaseBase).href} /\n`).join('');
    return {
        image: {
            dockerfile: `# syntax=docker/dockerfile:1\n${archives}FROM \${TARGETARCH} AS release\nFROM debian:trixie-slim\nRUN apt-get update && apt-get install --yes --no-install-recommends libatomic1 && rm -rf /var/lib/apt/lists/* && useradd --uid 1000 --user-group node && install -d -o node -g node ${[MOUNT, ...volumes.map(({ target }) => target)].join(' ')}\nCOPY --from=release /${release}-*/bin/node /usr/local/bin/\nWORKDIR /app\nCOPY --chown=node:node . .\nUSER node\nENTRYPOINT ["node"]\nCMD ["${WebApp.bundle.entry}.js"]\n`,
            context: { location: bundle },
        },
        healthcheck: ['CMD', 'node', '--input-type=module', '--eval', `const response = await fetch('http://127.0.0.1:${port}${WebApp.bundle.readiness}'); if (response.status !== ${HttpStatus.fromLiteral('NoContent')}) throw new Error('HTTP ' + response.status);`],
        env: Record.set(Record.getSomes<string, string | Redacted.Redacted<string>>(variables), 'PORT', `${port}`),
        volumes,
        buckets: Record.mapEntries(Record.filter(app.env, WebApp.Binding.$is('bucket')), ({ abort, expire, cors }, variable) => [app.resource(mode, variable), { kept, abort, expire: expire[mode], cors }]),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { deployMachine };
