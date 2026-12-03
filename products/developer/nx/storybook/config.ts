import { join, posix, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Worker } from 'node:worker_threads';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { inside, required, within } from '@rasm/nx/inference';
import { NxError, request } from '@rasm/nx/runtime';
import { Array, Effect, Option, Schema } from 'effect';

// --- [MODELS] --------------------------------------------------------------------------

const Loaded = Schema.Struct({
    named: Schema.Array(Schema.String),
    stories: Schema.Array(Schema.Struct({ directory: Schema.String, files: Schema.String })),
    staticPaths: Schema.Array(Schema.String),
    staticFound: Schema.Boolean,
    loaded: Schema.Array(Schema.Tuple([Schema.String, Schema.String, Schema.String])),
}).annotate({
    description:
        'The framework and addon package names Storybook read from a main config, each stories folder relative to the workspace root with its file glob, the folder or file of each staticDirs entry relative to the workspace root, whether mapStaticDir found every one, and the resolved URL, specifier, and importing module URL of every import its load resolved',
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const braced = (glob: string): string => {
    const flat = glob.replaceAll(/@\((?<choices>[^()]*)\)/gu, (_group, choices: string) => `{${choices.replaceAll('|', ',')}}`);
    return flat === glob ? glob : braced(flat);
};

const read = Effect.fnUntraced(function* (workspaceRoot: string, file: string) {
    const main = join(workspaceRoot, file);
    const { named, stories, staticPaths, staticFound, loaded } = yield* request(
        Effect.sync(() => new Worker(new URL(import.meta.resolve('#/worker')), { workerData: [main, workspaceRoot] })),
        Loaded,
        NxError.of({ _tag: 'Unloaded', tool: 'storybook' }, file),
    );
    const local = Option.liftThrowable((url: string) => normalizePath(relative(workspaceRoot, fileURLToPath(url))));
    const imported = Array.getSomes(loaded.map(([, specifier, parent]) => Option.as(Option.filter(local(parent), within), [specifier, parent] as const)));
    const [{ packages: framed, linked, installed: tools }, { packages: reached, installed }] = yield* Effect.all([required([['storybook', main], ...named.map((name) => [name, main] as const)]), required(imported)]);
    return {
        packages: [...framed, ...reached],
        linked,
        installed: Array.dedupe([...tools, ...installed]),
        globs: Array.dedupe([
            ...stories.map(({ directory, files }) => posix.join(directory, braced(files))).filter(inside('.')),
            ...staticPaths
                .map((at) => posix.normalize(normalizePath(at)))
                .filter(within)
                .map(escapeGlob),
        ]),
        staticFound,
        sources: Array.dedupe(Array.getSomes(loaded.map(([url]) => local(url)))).filter(within),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
