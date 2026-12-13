import { dirname, join, relative } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { Release } from '@rasm/nx/release';
import { run } from '@rasm/process/child/run';
import { Array, Cache, Cause, Console, DateTime, Effect, FileSystem, Option, Record, Result, Schema, SemVer, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';
import { SwiftPackage } from '#/swift-package';

// --- [MODELS] --------------------------------------------------------------------------

const Tag = Schema.Struct({ tag: Schema.String, version: Schema.SemVerFromString, published: Schema.DateTimeUtcFromString });

const Requirement = Schema.Struct({
    package: Schema.String,
    url: Schema.String,
    from: Schema.SemVerFromString,
});

class ContainerUpgrade extends Schema.Opaque<ContainerUpgrade>()(
    Schema.Struct({
        lock: Schema.String,
        cloned: Schema.String,
        seed: Schema.optionalKey(Schema.String),
        resolve: Schema.NonEmptyArray(Schema.String),
    }),
) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const upgrade = executor(
    Schema.Struct({
        dryRun: executor.dryRun,
        packages: Schema.Array(Schema.String)
            .annotate({ description: 'Package folders, each passed as --package-path', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        requirements: Schema.Array(Requirement)
            .annotate({ description: 'Remote requirements with a range up to the next major or minor', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        containers: Schema.Array(ContainerUpgrade)
            .annotate({ description: 'Xcode containers whose Package.resolved files are relinked and resolved after SwiftPM updates', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }).annotate({
        description: 'Moves each remote requirement of Package.swift with a range up to the next major or minor to the highest semver tag of its repository, updates Package.resolved via swift package update, and resolves Xcode container package dependencies',
    }),
    function* ({ packages, requirements, containers, dryRun }, { root }) {
        const [fs, scratch] = yield* Effect.all([FileSystem.FileSystem, SwiftPackage.scratch]);
        const uniqueRequirements = Array.dedupeWith(requirements, (left, right) => left.package === right.package && left.url === right.url && SemVer.equals(left.from, right.from));
        const tagCache = yield* Cache.make({
            capacity: Number.POSITIVE_INFINITY,
            lookup: Effect.fnUntraced(function* (url: string) {
                const bare = yield* fs.makeTempDirectoryScoped();
                yield* run(['git', 'init', '--quiet', '--bare', bare], { cwd: root });
                yield* run(['git', '-C', bare, 'fetch', '--quiet', '--depth=1', '--filter=tree:0', '--no-tags', url, 'refs/tags/*:refs/tags/*'], { cwd: root });
                const { stdout } = yield* run(['git', '-C', bare, 'for-each-ref', '--format=%(refname:strip=2)%09%(creatordate:iso-strict)', 'refs/tags'], { cwd: root });
                return Array.filterMap(stdout.matchAll(/^(?<tag>v?(?<version>\S+))\t(?<published>\S+)$/gmu), ({ groups }) => Schema.decodeUnknownResult(Tag)(groups));
            }, Effect.scoped),
        });
        const moves = yield* Effect.filterMapEffect(
            uniqueRequirements,
            Effect.fnUntraced(function* ({ package: folder, url, from }) {
                const tags = yield* Cache.get(tagCache, url);
                const file = join(root, folder, 'Package.swift');
                const stated = SemVer.format(from);
                return Option.match(Release.selectNewest(from, tags), {
                    onNone: () => Result.failVoid,
                    onSome: (head) => Result.succeed({ ...head, file, url, from: stated, to: SemVer.format(head.version), bound: new RegExp(`(?<="${RegExp.escape(url)}"[^)]*?")${RegExp.escape(stated)}(?=")`, 'u') }),
                });
            }),
            { concurrency: 16 },
        );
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
        yield* Effect.forEach(packages, (folder) => runSanitized(['swift', 'package', '--package-path', folder, '--scratch-path', scratch(folder), 'update', ...(dryRun ? ['--dry-run'] : [])], { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        yield* Effect.forEach(
            containers,
            Effect.fnUntraced(function* ({ lock, cloned, seed, resolve }) {
                const lockPath = join(root, lock);
                const seeded = yield* Effect.filter(Array.fromNullishOr(seed), (held) => fs.exists(join(root, held)));
                yield* dryRun
                    ? Console.log(`would clean: ${cloned}`).pipe(Effect.andThen(Effect.forEach(Array.fromNullishOr(seed), (held) => Console.log(`would link: ${lock} -> ${relative(dirname(lock), held)}`), { discard: true })), Effect.andThen(Console.log(`would run: ${CommandLine.display(resolve)}`)))
                    : Effect.forEach([join(root, cloned, 'workspace-state.json'), join(root, cloned, 'checkouts'), lockPath], (at) => fs.remove(at, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true }).pipe(
                          Effect.andThen(Effect.forEach(seeded, (held) => fs.makeDirectory(dirname(lockPath), { recursive: true }).pipe(Effect.andThen(fs.symlink(relative(dirname(lock), held), lockPath))), { discard: true })),
                          Effect.andThen(runSanitized(resolve, { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' })),
                      );
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { upgrade };
