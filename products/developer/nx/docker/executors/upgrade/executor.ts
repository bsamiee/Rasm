import { join } from 'node:path';
import { executor, spawn } from '@rasm/nx/runtime';
import { Array, Console, Effect, FileSystem, flow, Number, Order, Record, Schema } from 'effect';
import { applyEdits, modify } from 'jsonc-parser';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({ dryRun: Schema.Boolean.annotate({ description: 'Prints each move and writes nothing, as NX_DRY_RUN=true does' }).pipe(Schema.optionalKey), images: Schema.Record(Schema.String, Schema.String).annotate({ description: 'Image reference each name of nx.metadata.docker.images holds' }) }).annotate({
        title: 'Upgrade',
        description:
            "Moves the tag of each image nx.metadata.docker.images of the project's package.json names to the newest tag regctl tag ls lists for its repository in the same form, the same leading v, count of version numbers, and text after them, rewriting each reference in place; under a dry run prints each move and writes nothing",
    }),
    function* ({ dryRun, images }, { project, root }) {
        const byNumbers = Order.make(flow(new Intl.Collator('en', { numeric: true }).compare, Number.sign));
        const pins = Record.collect(images, (name, from) => Array.fromNullishOr(/^(?<repository>[^@]+):(?<version>v?\d+(?:\.\d+)*)(?<tail>[\w.-]*)$/u.exec(from)?.groups).map(({ repository = '', version = '', tail = '' }) => ({ name, from, repository, version, tail }))).flat();
        const [references, failures] = yield* Effect.partition(
            pins,
            Effect.fnUntraced(function* ({ name, from, repository, version, tail }) {
                const tags = yield* spawn(['regctl', 'tag', 'ls', repository, '--include', `${version.replaceAll(/\d+/gu, '[0-9]+')}${tail}`.replaceAll('.', '[.]')], { cwd: root });
                return { name, from, to: Array.max([from, ...tags.split('\n').map((tag) => `${repository}:${tag}`)], byNumbers) };
            }),
            { concurrency: 'unbounded' },
        );
        const moves = references.filter(({ from, to }) => from !== to);
        const file = join(project.data.root, 'package.json');
        yield* Effect.forEach(moves, ({ name, from, to }) => Console.log(`${name} ${from} -> ${to} in ${file}`), { discard: true });
        const fs = yield* FileSystem.FileSystem;
        const text = yield* fs.readFileString(join(root, file));
        const edits = moves.flatMap(({ name, to }) => modify(text, ['nx', 'metadata', 'docker', 'images', name], to, {}));
        yield* dryRun || edits.length === 0 ? Effect.void : fs.writeFileString(join(root, file), applyEdits(text, edits));
        yield* failures.length === 0 ? Effect.void : Effect.fail(failures);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
