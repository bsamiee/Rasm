import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { workspaceRoot } from '@nx/devkit';
import type { PulumiProgram } from '@rasm/nx-pulumi/program';
import { runProcess } from '@rasm/process/run';
import { Config, Effect, FileSystem, Record, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { Inventory } from '#/inventory';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePackageManifest = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, description: Schema.NonEmptyString, repository: Schema.Struct({ url: Schema.TemplateLiteralParser(['git+https://github.com/', Schema.NonEmptyString, '/', Schema.NonEmptyString, '.git']) }) })));
const decodeSecrets = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.String)));
const decodeHead = Schema.decodeUnknownEffect(Schema.Tuple([Schema.NonEmptyString, Schema.NonEmptyString]));

const readPackageManifest = FileSystem.FileSystem.use((fs) => fs.readFileString(join(workspaceRoot, 'package.json'))).pipe(Effect.flatMap(decodePackageManifest));
const environment = Effect.gen(function* () {
    const [revision, head] = yield* Effect.flatMap(runProcess(['git', 'rev-parse', 'HEAD', '--symbolic-full-name', 'HEAD'], { cwd: workspaceRoot }), ({ lines }) => decodeHead(lines));
    const { sha, ref } = yield* Config.all(Record.map({ sha: 'GITHUB_SHA', ref: 'GITHUB_REF' }, (name) => Config.String(name).pipe(Config.withDefault(''))));
    const production = `refs/heads/${getBaseRef(readNxJson(workspaceRoot)).replace(/^origin\//v, '')}`;
    return (head === 'HEAD' && sha === revision ? ref : head) === production ? 'production' : 'preview';
});
const localBackend = Effect.gen(function* () {
    const backend = join(yield* Config.NonEmptyString('XDG_STATE_HOME').pipe(Config.withDefault(join(homedir(), '.local', 'state'))), 'pulumi');
    yield* FileSystem.FileSystem.use((fs) => fs.makeDirectory(backend, { recursive: true }));
    return { PULUMI_BACKEND_URL: pathToFileURL(backend).href, PULUMI_CONFIG_PASSPHRASE: '', PULUMI_DIY_BACKEND_DISABLE_CHECKPOINT_BACKUPS: 'true' };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const program = Effect.fnUntraced(function* ({ scope, hosted, app }) {
    const [manifest, secrets, inventory] = yield* Effect.all([readPackageManifest, Effect.flatMap(runProcess(['doppler', 'secrets', 'download', '--no-file', '--format', 'json', '--config', { local: 'dev', cloud: 'deploy' }[scope]], { cwd: workspaceRoot }), ({ stdout }) => decodeSecrets(stdout)), Inventory.read], {
        concurrency: 'unbounded',
    });
    const [, organization, , name] = manifest.repository.url;
    const localDomain = `${manifest.name}.localhost`;
    const env = { ...secrets, CLOUDFLARE_ACCOUNT_ID: inventory.cloudflare.accountId };
    const load = (file: string) =>
        Effect.flatMap(
            Effect.promise(() => import('#/hosted-app')),
            ({ HostedApp }) => HostedApp.load(file),
        );
    return yield* {
        local: Effect.gen(function* () {
            const { dockerHost } = yield* Effect.promise(() => import('#/docker-host'));
            const { registered, application, infrastructure } = yield* dockerHost(localDomain, inventory.docker);
            const stack = app === undefined ? infrastructure : application((yield* load(app.config)).app, app.outputs);
            return { ...stack, ...(registered ? { organization, env } : { env: { ...env, ...(yield* localBackend) } }) };
        }),
        cloud: Effect.gen(function* () {
            const googleProject = `${manifest.name}-release`;
            const stack =
                app === undefined
                    ? { name: manifest.name, resources: (yield* Effect.promise(() => import('#/cloud-resources'))).createCloudResources(inventory, { description: manifest.description, owner: organization, name, project: manifest.name, googleProject, hosted, localDomain }) }
                    : (yield* load(app.config)).createCloudflareStack(yield* environment, manifest.name);
            return { ...stack, organization, env: { ...env, GOOGLE_PROJECT: googleProject, ...Record.getSomes({ DOPPLER_TOKEN: Record.get(secrets, 'DOPPLER_IAC_TOKEN') }) } };
        }),
    }[scope];
}) satisfies PulumiProgram;

// --- [EXPORTS] -------------------------------------------------------------------------

export { program };
