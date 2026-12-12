import { ProcessTree } from '@rasm/process/tree';
import { Array, DateTime, Duration, Effect, FileSystem, Option, Path, type Record, Result, Struct } from 'effect';
import { Memories } from '#/hooks/state/memories';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STALE_TRIED_AGE = Duration.days(60);
const ENCODER = new TextEncoder();
const OWNER_PID = /^(?<pid>\d+):/u;
const FENCED_CODE = /^```[^\n]*\n[\s\S]*?^```/gmu;
const WIKILINK = /\[\[(?<raw>[^\]\n]+)\]\]/gu;
const SOURCED_BLOCK = /\(sourced:\s*(?<entries>[^)\n]+)\)/gu;
const TRIED_DATE = /\(tried\s+(?<date>\d{4}-\d{2}-\d{2})\)/gu;
const RETIRED_TRIGGERS = /^triggers:/mu;
const TOP_LEVEL_TYPE = /^type:/mu;
const REQUIRED_METADATA = [/^\s+node_type:/mu, /^\s+modified:/mu, /^\s+originSessionId:/mu] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const analyze = Effect.fnUntraced(function* (
    folder: string,
    {
        repoRoot,
        recallStats,
    }: {
        readonly repoRoot: Option.Option<string>;
        readonly recallStats: { readonly total: number; readonly counts: Record.ReadonlyRecord<string, number> };
    },
) {
    const [memories, fs, path, now] = yield* Effect.all([Memories, FileSystem.FileSystem, Path.Path, DateTime.now]);
    const files = yield* memories.listFiles(folder);
    const stems = new Set(files.map(Struct.get('stem')));
    const indexText = yield* fs.readFileString(path.join(folder, Memories.indexName)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')));
    const trimmedIndex = indexText.trim();
    const indexLines = trimmedIndex === '' ? 0 : trimmedIndex.split('\n').length;
    const indexChars = trimmedIndex.length;
    const scanned = yield* Effect.forEach(
        files,
        Effect.fnUntraced(function* ({ stem, fullPath }) {
            const raw = yield* fs.readFileString(fullPath);
            const bytes = ENCODER.encode(raw).byteLength;
            const lines = raw.split(/\r?\n/u);
            const closing = lines[0] === '---' ? lines.slice(1, 30).indexOf('---') : -1;
            const frontmatter = closing === -1 ? '' : lines.slice(1, closing + 1).join('\n');
            const body = closing === -1 ? raw : lines.slice(closing + 2).join('\n');
            const prose = body.replaceAll(FENCED_CODE, '');
            const brokenLinks = [...prose.matchAll(WIKILINK)].flatMap(({ groups }) => {
                const target = groups?.['raw'] ?? '';
                return target === '' || target.includes('|') || target.includes('#') || !stems.has(target) ? [{ stem, link: target }] : [];
            });
            const candidates = Array.dedupe(
                [...prose.matchAll(SOURCED_BLOCK)].flatMap(({ groups }) =>
                    (groups?.['entries'] ?? '')
                        .split(/[,;]/u)
                        .map((part) =>
                            part
                                .trim()
                                .replaceAll(/^`|`$/gu, '')
                                .replace(/:L?\d+(?:-L?\d+)?$/u, ''),
                        )
                        .filter((candidate) => candidate !== '' && !/^(?:https?:\/\/|@|\/)/u.test(candidate) && candidate.includes('/') && !candidate.includes(' ') && !candidate.includes('*')),
                ),
            );
            const deadPaths = yield* Option.match(repoRoot, {
                onNone: () => Effect.succeed(Array.empty<{ readonly stem: string; readonly target: string }>()),
                onSome: (root) =>
                    Effect.filterMapEffect(
                        candidates,
                        (candidate) =>
                            Option.match(path.resolveWithin(root, candidate), {
                                onNone: () => Effect.succeed(Result.failVoid),
                                onSome: (resolved) =>
                                    fs.exists(resolved).pipe(
                                        Effect.map((ok) => (ok ? Result.failVoid : Result.succeed({ stem, target: candidate }))),
                                        Effect.orElseSucceed(() => Result.failVoid),
                                    ),
                            }),
                        { concurrency: 'unbounded' },
                    ),
            });
            const staleTried = [...prose.matchAll(TRIED_DATE)].flatMap(({ groups }) => {
                const date = groups?.['date'] ?? '';
                return Option.exists(DateTime.make(date), (parsed) => parsed.pipe(DateTime.distance(now), Duration.isGreaterThan(STALE_TRIED_AGE))) ? [{ stem, date }] : [];
            });
            return {
                stem,
                bytes,
                oversized: bytes > 4096,
                brokenLinks,
                deadPaths,
                missingMetadata: REQUIRED_METADATA.some((pattern) => !pattern.test(frontmatter)),
                retiredTriggers: RETIRED_TRIGGERS.test(frontmatter),
                topLevelType: TOP_LEVEL_TYPE.test(frontmatter),
                staleTried,
            };
        }),
        { concurrency: 'unbounded' },
    );
    return {
        fileCount: scanned.length,
        totalBytes: scanned.reduce((sum, item) => sum + item.bytes, 0),
        indexLines,
        indexChars,
        oversized: scanned.filter(({ oversized }) => oversized).map(({ stem, bytes }) => ({ stem, bytes })),
        brokenLinks: scanned.flatMap(Struct.get('brokenLinks')),
        deadPaths: scanned.flatMap(Struct.get('deadPaths')),
        missingMetadata: scanned.filter(({ missingMetadata }) => missingMetadata).map(Struct.get('stem')),
        retiredTriggers: scanned.filter(({ retiredTriggers }) => retiredTriggers).map(Struct.get('stem')),
        topLevelType: scanned.filter(({ topLevelType }) => topLevelType).map(Struct.get('stem')),
        staleTried: scanned.flatMap(Struct.get('staleTried')),
        unrecalledStems: recallStats.total > 0 ? files.map(Struct.get('stem')).filter((stem) => (recallStats.counts[stem] ?? 0) === 0) : [],
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const DreamProbes = {
    isPidAlive: (owner: string) =>
        Option.fromNullishOr(OWNER_PID.exec(owner)?.groups?.['pid']).pipe(
            Option.map(Number),
            Option.filter((pid) => Number.isInteger(pid) && pid >= 0),
            Option.match({
                onNone: () => Effect.succeed(false),
                onSome: (pid) =>
                    pid === 0
                        ? Effect.succeed(true)
                        : ProcessTree.read.pipe(
                              Effect.map((tree) => Option.isSome(tree.get(pid))),
                              Effect.orElseSucceed(() => true),
                          ),
            }),
        ),
    analyze,
    format: (report: Effect.Success<ReturnType<typeof analyze>>): string =>
        [
            `Corpus: ${report.fileCount} topic files (${report.totalBytes} B), MEMORY.md ${report.indexLines}/200 lines, ${report.indexChars}/25000 UTF-16 chars`,
            ...(Array.isReadonlyArrayNonEmpty(report.oversized) ? [`Oversized (>4096 B): ${report.oversized.map(({ stem, bytes }) => `${stem} (${bytes} B)`).join(', ')}`] : []),
            ...(Array.isReadonlyArrayNonEmpty(report.brokenLinks) ? [`Broken/illegal wikilinks: ${report.brokenLinks.map(({ stem, link }) => `${stem}:[[${link}]]`).join(', ')}`] : []),
            ...(Array.isReadonlyArrayNonEmpty(report.deadPaths) ? [`Dead sourced paths: ${report.deadPaths.map(({ stem, target }) => `${stem}:${target}`).join(', ')}`] : []),
            ...(Array.isReadonlyArrayNonEmpty(report.missingMetadata) ? [`Missing harness metadata: ${report.missingMetadata.join(', ')}`] : []),
            ...(Array.isReadonlyArrayNonEmpty(report.retiredTriggers) ? [`Retired triggers key: ${report.retiredTriggers.join(', ')}`] : []),
            ...(Array.isReadonlyArrayNonEmpty(report.topLevelType) ? [`Top-level type key: ${report.topLevelType.join(', ')}`] : []),
            ...(Array.isReadonlyArrayNonEmpty(report.staleTried) ? [`Stale (tried >60d): ${report.staleTried.map(({ stem, date }) => `${stem} (${date})`).join(', ')}`] : []),
            ...(Array.isReadonlyArrayNonEmpty(report.unrecalledStems) ? [`Unrecalled stems (0 recalls): ${report.unrecalledStems.join(', ')}`] : []),
        ].join('\n'),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { DreamProbes };
