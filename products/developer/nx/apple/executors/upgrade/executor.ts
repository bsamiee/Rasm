import { join } from 'node:path';
import { Dry, executor, spawned } from '@rasm/nx/runtime';
import { newest } from '@rasm/nx/versioning';
import { Array, Cause, Console, DateTime, Effect, FileSystem, Option, Schema, SemVer } from 'effect';
import { execute as run } from '#/executors/run/executor';

// --- [MODELS] --------------------------------------------------------------------------

const Tag = Schema.Struct({ tag: Schema.String, version: Schema.SemVerFromString, published: Schema.DateTimeUtcFromString });

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        ...Dry.fields,
        package: Schema.String.annotate({ description: 'Package folder the plugin infers, passed as --package-path' }),
        requirements: Schema.Array(Schema.Struct({ url: Schema.String, from: Schema.SemVerFromString })).annotate({ description: 'Remote requirements of Package.swift whose range ends at the next major, the range from: states' }),
    }).annotate({
        title: 'Upgrade',
        description:
            "Moves the lower bound of each requirement of Package.swift to the highest semver tag of its repository, a prerelease tag counting where it names no commit build and was published at or after the bound's own tag, as SwiftPM admits a prerelease only into a range with a prerelease bound, then moves Package.resolved with swift package update",
    }),
    function* ({ package: root, requirements, dryRun }, context) {
        const [cwd, file] = [context.root, join(context.root, root, 'Package.swift')];
        const fs = yield* FileSystem.FileSystem;
        const source = yield* fs.readFileString(file);
        const heads = yield* Effect.forEach(
            requirements,
            Effect.fnUntraced(function* ({ url, from }) {
                const bare = yield* fs.makeTempDirectoryScoped();
                yield* spawned(['git', 'init', '--quiet', '--bare', bare], { cwd });
                yield* spawned(['git', '-C', bare, 'fetch', '--quiet', '--depth=1', '--filter=tree:0', '--no-tags', url, 'refs/tags/*:refs/tags/*'], { cwd });
                const listed = yield* spawned(['git', '-C', bare, 'for-each-ref', '--format=%(refname:strip=2)%09%(creatordate:iso-strict)', 'refs/tags'], { cwd });
                const tags = Array.filterMap(listed.matchAll(/^(?<tag>v?(?<version>\S+))\t(?<published>\S+)$/gmu), ({ groups }) => Schema.decodeUnknownResult(Tag)(groups));
                const stated = SemVer.format(from);
                return Option.map(newest(from, tags), (head) => ({ ...head, url, from: stated, to: SemVer.format(head.version), bound: new RegExp(`(?<="${RegExp.escape(url)}"[^)]*?")${RegExp.escape(stated)}(?=")`, 'u') }));
            }),
            { concurrency: 'unbounded' },
        );
        const moves = Array.getSomes(heads);
        yield* Effect.validate(moves, ({ url, from, bound }) => (bound.test(source) ? Effect.void : new Cause.UnknownError(url, `${file} states no "${from}" lower bound inside the .package call naming "${url}"`)), { discard: true });
        yield* Effect.forEach(moves, ({ url, from, to, tag, published }) => Console.log(`${url} ${from} -> ${to} (tag ${tag}, published ${DateTime.formatIso(published)}) in ${file}`), { discard: true });
        const moved = moves.reduce((text, { bound, to }) => text.replace(bound, to), source);
        yield* dryRun || moved === source ? Effect.void : fs.writeFileString(file, moved);
        yield* Effect.promise(() => run({ runs: [['swift', 'package', '--package-path', root, 'update', ...(dryRun ? ['--dry-run'] : [])]] }, context));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
