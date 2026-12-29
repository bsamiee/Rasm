import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { workspaceRoot } from '@nx/devkit';
import type { PulumiProgram } from '@rasm/nx-pulumi/program';
import { runProcess } from '@rasm/process/run';
import { Config, Effect, FileSystem, Record, Schema } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { getBaseRef } from 'nx/src/utils/command-line-utils';
import { DockerHost } from '#/docker-host';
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
    const [
        {
            name: project,
            description,
            repository: {
                url: [, organization, , name],
            },
        },
        secrets,
        inventory,
    ] = yield* Effect.all([readPackageManifest, Effect.flatMap(runProcess(['doppler', 'secrets', 'download', '--no-file', '--format', 'json', '--config', { local: 'dev', cloud: 'deploy' }[scope]], { cwd: workspaceRoot }), ({ stdout }) => decodeSecrets(stdout)), Inventory.read], { concurrency: 'unbounded' });
    const localDomain = `${project}.localhost`;
    const env = { ...secrets, CLOUDFLARE_ACCOUNT_ID: inventory.cloudflare.accountId };
    const load = (config: string) =>
        Effect.flatMap(
            Effect.promise(() => import('#/hosted-app')),
            ({ HostedApp }) => HostedApp.load(config),
        );
    return yield* {
        local: Effect.gen(function* () {
            const engine = yield* DockerHost.readEngine(localDomain, inventory.docker);
            const stack = app === undefined ? DockerHost.createStack(engine) : (yield* load(app.config)).createContainerStack(engine, app.outputs);
            return { ...stack, ...(engine.name === null ? { env: { ...env, ...(yield* localBackend) } } : { organization, env }) };
        }),
        cloud: Effect.gen(function* () {
            const googleProject = `${project}-release`;
            const stack =
                app === undefined
                    ? { name: project, resources: (yield* Effect.promise(() => import('#/cloud-resources'))).createCloudResources(inventory, { description, owner: organization, name, project, googleProject, hosted, localDomain }) }
                    : (yield* load(app.config)).createCloudflareStack(yield* environment, project);
            return { ...stack, organization, env: { ...env, GOOGLE_PROJECT: googleProject, ...Record.getSomes({ DOPPLER_TOKEN: Record.get(secrets, 'DOPPLER_IAC_TOKEN') }) } };
        }),
    }[scope];
}) satisfies PulumiProgram;

// --- [EXPORTS] -------------------------------------------------------------------------

export { program };
