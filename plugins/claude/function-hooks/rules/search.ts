import type { FlagEdit, Table, Verdict } from '@rasm/agent-policy/policy';
import type { Invocation, Written } from '@rasm/shell/invocation';
import { Array, Effect, Option, Record, String } from 'effect';
import { covers, execute } from '#/rules/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Bound = Invocation['flags'][number];
type Clause = ReturnType<typeof parseExec>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const BATCHABLE: ReadonlySet<string> = new Set(['du', 'stat', 'ls', 'file', 'wc', 'shasum', 'sha1sum', 'sha256sum', 'sha512sum', 'md5', 'md5sum', 'cksum', 'cat', 'rm', 'touch', 'chmod', 'chown', 'xattr']);
const perResult = 1000;
const walkers = {
    fd: {
        aliases: ['fdfind'],
        each: ['--exec'],
        execs: ['--exec', '--exec-batch'],
        nul: ['--print0'],
        terminated: false,
        capped: (words: Array.NonEmptyReadonlyArray<string>) => Array.appendAll(words, ['--max-results', `${perResult + 1}`]),
        batch: ({ bound }: Clause): Option.Option<Verdict<'Shell'> | FlagEdit> => Option.some({ rename: { '--exec': bound.spelling.startsWith('--') ? '--exec-batch' : '-X' } }),
        instead: 'pass -X where the command takes many paths, --format for a path template, else narrow the search',
    },
    find: {
        aliases: ['gfind'],
        each: ['-exec', '-execdir'],
        execs: ['-exec', '-execdir', '-ok', '-okdir'],
        nul: ['-print0'],
        terminated: true,
        capped: (words: Array.NonEmptyReadonlyArray<string>) => Array.make('/bin/sh', '-c', `"$@" | head -n ${perResult + 1}`, 'sh', ...words),
        batch: ({ terminator }: Clause): Option.Option<Verdict<'Shell'> | FlagEdit> =>
            Option.map(
                Option.flatMap(terminator, ({ node }) => node),
                (word) => ({ edit: (editor) => [editor.replace(word, ['+'])] }),
            ),
        instead: 'end it with {} + where the command takes many paths, else narrow the search',
    },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseExec = ({ words, inner }: Invocation, bound: Bound) => {
    const head = Option.flatMap(Array.head(bound.values), ({ node }) => node);
    const command = Array.findFirst(inner, (nested) => Option.exists(Option.all([nested.head, head]), ([run, written]) => run === written));
    const given = Option.getOrElse(
        Option.map(command, ({ words: run }) => run),
        Array.empty<Written>,
    );
    const fed = given.flatMap(({ field }, at) => (field.pieces.some((piece) => piece._tag === 'Unknown' && piece.origin._tag === 'Input') ? [at] : []));
    const trailing = Array.isReadonlyArrayNonEmpty(given) && fed.length === 1 && fed[0] === given.length - 1 && Array.lastNonEmpty(given).field.pieces.length === 1;
    const program = Option.getOrElse(
        Option.flatMap(command, ({ name }) => name),
        () => '',
    );
    const terminator = Option.filter(Array.get(words, words.indexOf(Option.getOrElse(Array.last(bound.values), () => bound.spelled)) + 1), (word) => word.spells(';'));
    return { bound, program, batches: trailing && BATCHABLE.has(program), terminator };
};

// --- [RULES] ---------------------------------------------------------------------------

const search: Table = {
    ...Record.fromEntries(
        Record.collect(walkers, (program, walker) => [
            `${program}.batched`,
            {
                program,
                aliases: walker.aliases,
                decide: Effect.fnUntraced(function* (invocation: Invocation) {
                    const clauses = invocation.flags
                        .filter(({ flag }) => flag.spells(...walker.each))
                        .map((bound) => parseExec(invocation, bound))
                        .filter(({ terminator }) => !walker.terminated || Option.isSome(terminator));
                    const batched = clauses.map((clause) => (clause.batches ? walker.batch(clause) : Option.none()));
                    const among = (names: readonly string[]) => invocation.flags.filter(({ flag }) => flag.spells(...names));
                    const dropped = new Set([...among(walker.execs).flatMap((bound) => [bound.spelled, ...bound.values, ...Option.toArray(parseExec(invocation, bound).terminator)]), ...among(walker.nul).map(({ spelled }) => spelled)]);
                    const words = Option.filter(Option.all(invocation.words.filter((word) => !dropped.has(word)).map(({ text }) => text)), Array.isArrayNonEmpty);
                    const folder = Option.filter(invocation.cwd, () => batched.some(Option.isNone) && !invocation.has('-delete', '-ok', '-okdir', '-fprint', '-fprint0', '-fls'));
                    const found = yield* Effect.transposeOption(Option.map(Option.all([words, folder]), ([given, at]) => execute(at)(walker.capped(given))));
                    const flood = Option.exists(found, ({ stdout, code }) => code === 0 && stdout.split('\n').filter(String.isNonEmpty).length > perResult);
                    return Array.zip(clauses, batched).flatMap(([{ bound, program: spawned }, batch]) =>
                        Option.match(batch, {
                            onSome: (verdict) => [verdict],
                            onNone: (): readonly (Verdict<'Shell'> | FlagEdit)[] => (flood ? [{ subject: `${program} ${bound.spelling} ${spawned}`, deny: `starts a process for each of over ${perResult} results, which exhausts the kernel task table`, values: { instead: walker.instead } }] : []),
                        }),
                    );
                }),
            },
        ]),
    ),
    'walk.wide': {
        action: 'Shell',
        decide: ({ dialect }, { invocations, path }) => {
            const home = dialect.environment['HOME'] ?? '/';
            const walks = invocations.flatMap((invocation) => {
                const depths = invocation.values('--max-depth', '-maxdepth').map(({ text }) => Option.match(text, { onNone: () => Number.NaN, onSome: Number }));
                const sized = invocation.runs('du');
                const shallow = !sized && Array.isReadonlyArrayNonEmpty(depths) && depths.every((depth) => depth <= 2);
                const trees = invocation.reads.filter(({ pieces }) => Option.exists(Array.last(pieces), (piece) => piece._tag === 'Wild' && piece.text === '/**')).map(({ prefix }) => prefix.replace(/\/+$/u, '') || '/');
                const instead = `pass a project folder${sized ? '' : ', or a depth of 2 at most'}`;
                return shallow ? [] : trees.filter((folder) => covers(path, folder, home)).map((folder) => ({ subject: `${invocation.label} ${folder}`, deny: 'walks the whole home folder', values: { instead } }));
            });
            return Array.dedupe(walks);
        },
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { search };
