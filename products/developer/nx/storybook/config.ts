import { join, posix } from 'node:path';
import { escapeGlob, normalizePath } from '@nx/devkit';
import { inside, within } from '@rasm/nx/files';
import { required, type Workspace } from '@rasm/nx/inference';
import { Array, Effect, Option, Schema } from 'effect';
import storybook from 'storybook/package.json' with { type: 'json' };

// --- [MODELS] --------------------------------------------------------------------------

const Config = Schema.Struct({
    named: Schema.Array(Schema.String),
    stories: Schema.Array(Schema.Struct({ directory: Schema.String, files: Schema.String })),
    statics: Schema.String.pipe(Schema.OptionFromNullOr, Schema.Array),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const expandGroups = (glob: string): string => {
    const flat = glob.replaceAll(/@\((?<choices>[^()]*)\)/gu, (_group, choices: string) => `{${choices.replaceAll('|', ',')}}`);
    return flat === glob ? glob : expandGroups(flat);
};

const read = Effect.fnUntraced(function* ({ workspaceRoot, load }: Workspace, file: string) {
    const main = join(workspaceRoot, file);
    const {
        reply: { named, stories, statics },
        loaded,
        imports,
    } = yield* load(file, [main, workspaceRoot], Config);
    const [{ packages: framed, linked, installed: tools }, { packages: reached, installed }] = yield* Effect.all([required([[storybook.name, main], ...named.map((name) => [name, main] as const)]), required(imports)]);
    return {
        packages: Array.dedupe([...framed, ...reached]),
        linked,
        globs: Array.dedupe([...stories.map(({ directory, files }) => posix.join(directory, expandGroups(files))).filter(inside('.')), ...Array.getSomes(statics).map(normalizePath).filter(within).map(escapeGlob)]),
        loaded,
        ...(statics.every(Option.isSome) ? { sources: loaded, installed: Array.dedupe([...tools, ...installed]) } : { sources: [] }),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { read };
