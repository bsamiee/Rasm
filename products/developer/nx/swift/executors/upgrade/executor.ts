import { dirname, join, relative } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { newest } from '@rasm/nx/newest';
import { run } from '@rasm/process/run';
import { Array, Cache, Cause, Console, DateTime, Effect, FileSystem, Option, Record, Result, Schema, SemVer, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { runCommand } from '#/command';

// --- [MODELS] --------------------------------------------------------------------------

const Tag = Schema.Struct({ tag: Schema.String, version: Schema.SemVerFromString, published: Schema.DateTimeUtcFromString });

const Requirement = Schema.Struct({
    package: Schema.String,
    url: Schema.String,
    from: Schema.SemVerFromString,
});

const ContainerUpgrade = Schema.Struct({
    lock: Schema.String,
    cloned: Schema.String,
    seed: Schema.optionalKey(Schema.String),
    resolve: Schema.NonEmptyArray(Schema.String),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const fetchRemoteTags = (cwd: string) =>
    Effect.fnUntraced(function* (url: string) {
        const fs = yield* FileSystem.FileSystem;
        const bare = yield* fs.makeTempDirectoryScoped();
        yield* run(['git', 'init', '--quiet', '--bare', bare], { cwd });
        yield* run(['git', '-C', bare, 'fetch', '--quiet', '--depth=1', '--filter=tree:0', '--no-tags', url, 'refs/tags/*:refs/tags/*'], { cwd });
        const { stdout: listed } = yield* run(['git', '-C', bare, 'for-each-ref', '--format=%(refname:strip=2)%09%(creatordate:iso-strict)', 'refs/tags'], { cwd });
        return Array.filterMap(listed.matchAll(/^(?<tag>v?(?<version>\S+))\t(?<published>\S+)$/gmu), ({ groups }) => Schema.decodeUnknownResult(Tag)(groups));
    }, Effect.scoped);

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        packages: Schema.Array(Schema.String)
            .annotate({ description: 'Package folders, each passed as --package-path', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        requirements: Schema.Array(Requirement)
            .annotate({ description: 'Remote requirements with a range up to the next major', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        containers: Schema.Array(ContainerUpgrade)
            .annotate({ description: 'Xcode containers whose Package.resolved files are relinked and resolved after SwiftPM updates', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
    }).annotate({
        description: 'Moves each remote requirement of Package.swift with a range up to the next major to the highest semver tag of its repository, updates Package.resolved via swift package update, and resolves Xcode container package dependencies',
    }),
    function* ({ packages, requirements, containers, dryRun }, { root: cwd }) {
        const fs = yield* FileSystem.FileSystem;
        const uniqueRequirements = Array.dedupeWith(requirements, (left, right) => left.package === right.package && left.url === right.url && SemVer.equals(left.from, right.from));
        const tagCache = yield* Cache.make({ capacity: Number.POSITIVE_INFINITY, lookup: fetchRemoteTags(cwd) });
        const moves = yield* Effect.filterMapEffect(
            uniqueRequirements,
            Effect.fnUntraced(function* ({ package: root, url, from }) {
                const tags = yield* Cache.get(tagCache, url);
                const [file, stated] = [join(cwd, root, 'Package.swift'), SemVer.format(from)];
                return Option.match(newest(from, tags), {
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
        yield* Effect.forEach(packages, (root) => runCommand(['swift', 'package', '--package-path', root, 'update', ...(dryRun ? ['--dry-run'] : [])], { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' }), { discard: true });
        yield* Effect.forEach(
            containers,
            Effect.fnUntraced(function* ({ lock, cloned, seed, resolve: resolveCmd }) {
                if (dryRun) {
                    yield* Console.log(`would clean: ${cloned}`);
                    if (seed !== undefined) {
                        yield* Console.log(`would link: ${lock} -> ${relative(dirname(lock), seed)}`);
                    }
                    yield* Console.log(`would run: ${CommandLine.display(resolveCmd)}`);
                    return;
                }
                const hasSeed = seed !== undefined && (yield* fs.exists(join(cwd, seed)));
                const removals = [join(cwd, cloned, 'workspace-state.json'), join(cwd, cloned, 'checkouts'), ...(hasSeed ? [] : [join(cwd, lock)])];
                yield* Effect.forEach(removals, (at) => fs.remove(at, { recursive: true, force: true }), { concurrency: 'unbounded', discard: true });
                if (seed !== undefined && hasSeed) {
                    const lockPath = join(cwd, lock);
                    yield* fs.makeDirectory(dirname(lockPath), { recursive: true });
                    yield* fs.remove(lockPath, { force: true });
                    yield* fs.symlink(relative(dirname(lock), seed), lockPath);
                }
                yield* runCommand(resolveCmd, { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
            }),
            { discard: true },
        );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
