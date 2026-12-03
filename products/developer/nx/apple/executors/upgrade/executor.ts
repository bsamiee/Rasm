import { join } from 'node:path';
import { executor, spawn } from '@rasm/nx/runtime';
import { newest } from '@rasm/nx/versioning';
import { Array, Cause, Console, DateTime, Effect, FileSystem, Option, Record, Schema, SemVer, Struct } from 'effect';
import { execute as run } from '#/executors/run/executor';

// --- [MODELS] --------------------------------------------------------------------------

const Tag = Schema.Struct({ tag: Schema.String, version: Schema.SemVerFromString, published: Schema.DateTimeUtcFromString });

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints each move and writes nothing, as NX_DRY_RUN=true does' }).pipe(Schema.optionalKey),
        packages: Schema.Array(Schema.String).annotate({ description: 'Package folders the plugin infers, each passed as --package-path' }),
        requirements: Schema.Array(Schema.Struct({ package: Schema.String, url: Schema.String, from: Schema.SemVerFromString })).annotate({ description: 'Remote requirements of each Package.swift whose range ends at the next major, the range from: states' }),
    }).annotate({
        title: 'Upgrade',
        description:
            "Moves the lower bound of each requirement of Package.swift to the highest semver tag of its repository, a prerelease tag counting where it names no commit build and was published at or after the bound's own tag, as SwiftPM admits a prerelease only into a range with a prerelease bound, then moves Package.resolved with swift package update",
    }),
    function* ({ packages, requirements, dryRun }, context) {
        const { root: cwd } = context;
        const fs = yield* FileSystem.FileSystem;
        const heads = yield* Effect.forEach(
            requirements,
            Effect.fnUntraced(function* ({ package: root, url, from }) {
                const bare = yield* fs.makeTempDirectoryScoped();
                yield* spawn(['git', 'init', '--quiet', '--bare', bare], { cwd });
                yield* spawn(['git', '-C', bare, 'fetch', '--quiet', '--depth=1', '--filter=tree:0', '--no-tags', url, 'refs/tags/*:refs/tags/*'], { cwd });
                const listed = yield* spawn(['git', '-C', bare, 'for-each-ref', '--format=%(refname:strip=2)%09%(creatordate:iso-strict)', 'refs/tags'], { cwd });
                const tags = Array.filterMap(listed.matchAll(/^(?<tag>v?(?<version>\S+))\t(?<published>\S+)$/gmu), ({ groups }) => Schema.decodeUnknownResult(Tag)(groups));
                const [file, stated] = [join(cwd, root, 'Package.swift'), SemVer.format(from)];
                return Option.map(newest(from, tags), (head) => ({ ...head, file, url, from: stated, to: SemVer.format(head.version), bound: new RegExp(`(?<="${RegExp.escape(url)}"[^)]*?")${RegExp.escape(stated)}(?=")`, 'u') }));
            }),
            { concurrency: 'unbounded' },
        );
        const moves = Array.getSomes(heads);
        const sources = yield* Effect.forEach(Record.toEntries(Array.groupBy(moves, Struct.get('file'))), ([file, moved]) => Effect.map(fs.readFileString(file), (text) => ({ file, text, moved })));
        yield* Effect.validate(
            sources.flatMap(({ text, moved }) => moved.filter(({ bound }) => !bound.test(text))),
            ({ file, url, from }) => new Cause.UnknownError(url, `${file} states no "${from}" lower bound inside the .package call naming "${url}"`),
            { discard: true },
        );
        yield* Effect.forEach(moves, ({ file, url, from, to, tag, published }) => Console.log(`${url} ${from} -> ${to} (tag ${tag}, published ${DateTime.formatIso(published)}) in ${file}`), { discard: true });
        yield* Effect.forEach(
            dryRun ? [] : sources,
            ({ file, text, moved }) =>
                fs.writeFileString(
                    file,
                    moved.reduce((held, { bound, to }) => held.replace(bound, to), text),
                ),
            { discard: true },
        );
        yield* Effect.promise(() => run({ runs: packages.map((root) => ['swift', 'package', '--package-path', root, 'update', ...(dryRun ? ['--dry-run'] : [])]) }, context));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
