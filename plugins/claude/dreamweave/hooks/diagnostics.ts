import { Array, Boolean, DateTime, Duration, Effect, FileSystem, Number, Option, Path, Predicate, Record, Struct } from 'effect';
import { MemoryFolder } from '#/hooks/memory-folder';
import { MemoryIndex } from '#/hooks/memory-index';

// --- [VALUES] --------------------------------------------------------------------------

const TRIED = { age: Duration.days(60), date: /\(tried\s+(?<value>\d{4}-\d{2}-\d{2})\)/gv } as const;
const SOURCED = /\(sourced:(?<value>[^\n\)]+)\)/gv;
const SOURCED_PATH = /^`?(?<path>(?!https?:\/\/|[\/@])[^\s*`]+?)(?::L?\d+(?:-L?\d+)?)?`?$/v;
const METADATA = ['node_type', 'modified', 'originSessionId'] as const;
const SECTIONS = Record.makeReducerUnion<string, string[]>(Array.makeReducerConcat<string>());

// --- [OPERATIONS] ----------------------------------------------------------------------

const marked = (text: string, mark: RegExp) => Array.fromIterable(text.matchAll(mark).map(({ groups }) => groups?.['value'] ?? ''));

const diagnose = Effect.fnUntraced(function* (folder: string, repo: Option.Option<string>, unread: readonly string[]) {
    const [folders, index, fs, path, now] = yield* Effect.all([MemoryFolder, MemoryIndex, FileSystem.FileSystem, Path.Path, DateTime.now]);
    const [files, { report }] = yield* Effect.all([folders.topics(folder), index.check(folder)], { concurrency: 'unbounded' });
    const isStale = (date: string) => Option.exists(DateTime.make(date), (tried) => Duration.isGreaterThan(DateTime.distance(tried, now), TRIED.age));
    const isDead = (source: string) =>
        repo.pipe(
            Option.flatMap((root) => path.resolveWithin(root, source)),
            Option.match({ onNone: () => Effect.succeed(true), onSome: (file) => Effect.orElseSucceed(fs.exists(file), () => true) }),
            Effect.map(Boolean.not),
        );
    const found = yield* Effect.forEach(
        files,
        Effect.fnUntraced(function* ({ stem, fullPath }) {
            const { body, frontmatter } = MemoryFolder.read(yield* fs.readFileString(fullPath));
            const sources = marked(body, SOURCED)
                .flatMap((entries) => entries.split(/[,;]/v))
                .map((entry) => SOURCED_PATH.exec(entry.trim())?.groups?.['path'] ?? '')
                .filter((source) => source.includes('/'));
            const dead = yield* Effect.filter(Array.dedupe(sources), isDead, { concurrency: 'unbounded' });
            return {
                'Dead sourced paths': dead.map((source) => `${stem}:${source}`),
                'Missing harness metadata': METADATA.every((key) => Predicate.hasProperty(frontmatter['metadata'], key)) ? [] : [stem],
                'Retired triggers key': Record.has(frontmatter, 'triggers') ? [stem] : [],
                'Top-level type key': Record.has(frontmatter, 'type') ? [stem] : [],
                'Stale (tried >60d)': marked(body, TRIED.date)
                    .filter(isStale)
                    .map((date) => `${stem} (${date})`),
            };
        }),
        { concurrency: 'unbounded' },
    );
    const sections = Record.filter({ ...SECTIONS.combineAll(found), 'Unrecalled stems (0 recalls)': unread }, Array.isReadonlyArrayNonEmpty);
    const bytes = Number.sumAll(files.map(Struct.get('size')));
    return { files: files.length, text: [`Corpus: ${files.length} topic files (${bytes} B)`, ...Option.toArray(report), ...Record.toEntries(sections).map(([title, held]) => `${title}: ${held.join(', ')}`)].join('\n') };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { diagnose };
