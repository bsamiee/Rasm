import { join, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { inside, within } from '@rasm/nx/files';
import { required } from '@rasm/nx/inference';
import { request } from '@rasm/nx/runtime';
import { Array, Effect, Option, Schema } from 'effect';
import storybook from 'storybook/package.json' with { type: 'json' };
import type { Task } from '#/worker';

// --- [MODELS] --------------------------------------------------------------------------

const Loaded = Schema.Struct({
    named: Schema.Array(Schema.String),
    stories: Schema.Array(Schema.Struct({ directory: Schema.String, files: Schema.String })),
    staticPaths: Schema.Array(Schema.String),
    staticFound: Schema.Boolean,
    loaded: Schema.Array(Schema.Tuple([Schema.String, Schema.String, Schema.String])),
});
type Loaded = typeof Loaded.Encoded;

// --- [OPERATIONS] ----------------------------------------------------------------------

const braced = (glob: string): string => {
    const flat = glob.replaceAll(/@\((?<choices>[^()]*)\)/gu, (_group, choices: string) => `{${choices.replaceAll('|', ',')}}`);
    return flat === glob ? glob : braced(flat);
};

const read = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const main = join(workspaceRoot, file);
    const { named, stories, staticPaths, staticFound, loaded } = yield* request(
        Effect.sync(() => new Worker(new URL(import.meta.resolve('#/worker')), { workerData: [main, workspaceRoot] satisfies Task })),
        Loaded,
        file,
    );
    const local = Option.liftThrowable((url: string) => normalizePath(relative(workspaceRoot, fileURLToPath(url))));
    const modules = Array.dedupe(Array.getSomes(loaded.map(([url]) => local(url)))).filter(within);
    const imported = Array.getSomes(loaded.map(([, specifier, parent]) => Option.as(Option.filter(local(parent), within), [specifier, parent] as const)));
    const [{ packages: framed, linked, installed: tools }, { packages: reached, installed }] = yield* Effect.all([required([[storybook.name, main], ...named.map((name) => [name, main] as const)]), required(imported)]);
    return {
        packages: Array.dedupe([...framed, ...reached]),
        linked,
        globs: Array.dedupe([...stories.map(({ directory, files }) => posix.join(directory, braced(files))).filter(inside('.')), ...staticPaths.map(normalizePath).filter(within).map(escapeGlob)]),
        loaded: modules,
        ...(staticFound ? { sources: modules, installed: Array.dedupe([...tools, ...installed]) } : { sources: [] }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Loaded, read };
