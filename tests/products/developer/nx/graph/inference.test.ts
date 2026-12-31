import { mkdirSync, readFileSync, symlinkSync, writeFileSync } from 'node:fs';
import { delimiter, dirname, join } from 'node:path';
import { execPath } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { workspaceRoot } from '@nx/devkit';
import { readNxJsonFromDisk } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Cause, Duration, Effect, Formatter, Function, Option, Predicate, Record, Schema } from 'effect';
import { expect } from 'vitest';
import { fixtures } from '#/fixtures';
import { InferenceReport } from '#/inference-report';

// --- [VALUES] --------------------------------------------------------------------------

const CHECKOUT = workspaceRoot;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeOption(Schema.fromJsonString(InferenceReport));
const manifestOf = (name: string) => Option.getOrThrow(Option.fromUndefinedOr(NxWorkspace.findManifest(name, join(CHECKOUT, 'package.json'))));

// --- [FIXTURES] ------------------------------------------------------------------------

const LOCK = Formatter.formatJson({ name: 'repository', lockfileVersion: 3, requires: true, packages: { '': { name: 'repository' } } });
const NODE = ['--disable-warning=ExperimentalWarning', `--import=${import.meta.resolve('#/trace')}`, fileURLToPath(import.meta.resolve('#/inference'))];
const PLUGINS = (readNxJsonFromDisk(CHECKOUT).plugins ?? []).map((entry) => (Predicate.isString(entry) ? entry : entry.plugin));
const TRACED = { NX_DAEMON: 'false', NX_ISOLATE_PLUGINS: 'false', GRAPH_PLUGINS: [join(CHECKOUT, 'products/developer/nx'), dirname(manifestOf(NxWorkspace.ownManifest.name))].join(delimiter), GRAPH_NX: dirname(manifestOf('nx')) };

const it = Workspace.it.extend('inferred', ({ workspace, scratch }) => async (plugin: string) => {
    const { options = {}, plain, files, links = {}, packages = [], tools = {}, variables = {} } = Option.getOrThrow(Record.get(fixtures, plugin));
    const folder = scratch('inference-');
    const bin = join(folder, 'bin');
    workspace
        .install(...[plugin, NxWorkspace.ownManifest.name, ...packages].map((name) => [name === '@typescript/native' ? 'typescript' : name, pathToFileURL(manifestOf(name)).href] as const))
        .write({
            '.gitignore': '.cache\nnode_modules\n',
            'nx.json': Formatter.formatJson({ plugins: [{ plugin, options, ...(plain !== undefined && { exclude: [`${plain}/**`] }) }, ...Array.fromNullishOr(plain).map((plainFolder) => ({ plugin, include: [`${plainFolder}/**`] }))] }),
            'package.json': '{ "name": "repository", "private": true }',
            'package-lock.json': LOCK,
            ...files,
        });
    Record.toEntries(links).forEach(([link, target]) => {
        symlinkSync(join(workspace.root, target), join(workspace.root, link), 'dir');
    });
    mkdirSync(bin);
    Record.toEntries(tools).forEach(([name, body]) => {
        writeFileSync(join(bin, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
    });
    const [file, args, { cwd, env, timeout }] = workspace.spawned(execPath, [...NODE, folder]);
    const { status, stderr } = await runProcess([file, ...args], {
        cwd,
        timeout,
        extendEnv: false,
        stdout: 'ignore',
        accepts: Function.constTrue,
        env: { ...TRACED, ...NxWorkspace.isolatedDirectories(join(folder, 'nx')), CACHE_DIR: join(workspace.root, '.cache'), GRAPH_TRACE: join(folder, 'trace.jsonl'), HOME: join(folder, 'home'), PATH: [bin, env.PATH].join(delimiter), TMPDIR: folder, XDG_CONFIG_HOME: join(folder, 'home/.config'), ...variables },
    }).pipe(Effect.provide(layer), Effect.runPromise);
    return Option.liftThrowable(() => readFileSync(join(folder, 'report.json'), 'utf-8'))().pipe(
        Option.flatMap(decodeReport),
        Option.getOrThrowWith(() => new Cause.UnknownError(plugin, `inference ended with ${Formatter.format(status._tag === 'Exited' ? status.code : status.signal)} and wrote no report\n${stderr}`)),
    );
});

// --- [TESTS] ---------------------------------------------------------------------------

it.for(PLUGINS)('%s infers one graph from the same files, with its cache as without one, after each change to what it reads and once that change is reverted, and under Windows path separators', { concurrent: true, timeout: Duration.toMillis('4 minutes') }, async (plugin, { inferred }) => {
    const { rows, ...base } = await inferred(plugin);

    expect(base).toStrictEqual({ errors: [], stable: true, separated: [] });
    expect(rows.filter(({ changesGraph }) => changesGraph)).not.toStrictEqual([]);
    expect(rows.filter(({ stale, reverted }) => stale.length + reverted.length > 0)).toStrictEqual([]);
});
