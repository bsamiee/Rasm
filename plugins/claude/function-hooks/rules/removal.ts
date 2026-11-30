import type { Table, Verdict } from '@rasm/agent-policy/policy';
import type { Invocation } from '@rasm/shell/invocation';
import { Array, Effect, Function, HashSet, Match, Option, type Path } from 'effect';
import { covers } from '#/rules/rule';

// --- [TYPES] ---------------------------------------------------------------------------

type Field = Invocation['deletes'][number];
type Origin = Extract<Field['pieces'][number], { readonly _tag: 'Unknown' }>['origin'];
type Denial = Extract<Verdict<'Shell'>, { readonly deny: string }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALPHANUMERIC = /[\p{L}\p{N}]/u;
const WILDCARD = /[*?[]/u;
const REMOVERS = ['rm', 'rimraf', 'trash', 'unlink', 'shred'];
const WALKERS = ['find', 'gfind', 'fd', 'fdfind'];
const RECURSION = ['-r', '-R', '--recursive'];
const nameTests = ['-name', '-iname', '-path', '-ipath', '-regex', '-iregex', '-wholename', '-iwholename'];
const eachPath = { instead: 'name each path you made, in full' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const deletesTrees = (invocation: Invocation) => invocation.has(...RECURSION) || invocation.runs('rimraf', 'trash');
const render = (field: Field) => field.pieces.map((piece) => Match.valueTags(piece, { Text: ({ text }) => text, Wild: ({ text }) => text, Secret: () => '<secret>', Unknown: ({ origin }) => (origin._tag === 'Variable' ? `$${origin.name}` : '<expansion>') })).join('');
const isMktemp = (origin: Origin): boolean =>
    Match.value(origin).pipe(
        Match.tag('Substitution', ({ programs }) => Array.isReadonlyArrayNonEmpty(programs) && programs.every((program) => program === 'mktemp')),
        Match.tag('Variable', ({ origins }) => HashSet.size(origins) > 0 && HashSet.every(origins, isMktemp)),
        Match.orElse(() => false),
    );
const sweeps = (walker: Invocation) => (walker.runs('fd', 'fdfind') ? !Option.exists(walker.operand(), (pattern) => ALPHANUMERIC.test(pattern)) : !walker.has(...nameTests));
const refuse =
    (path: Path.Path, cwd: string, walker: Option.Option<Invocation>) =>
    (invocation: Invocation): readonly Denial[] => {
        const subject = invocation.label;
        const [recursive, removes, walks] = [deletesTrees(invocation), invocation.runs(...REMOVERS), invocation.runs(...WALKERS)];
        const swept = Option.toArray(Option.filter(walker, sweeps)).flatMap((outer) =>
            Array.match(Array.getSomes(outer.reads.map(({ text }) => text)), { onEmpty: () => [Option.getOrElse(outer.cwd, Function.constant(cwd))], onNonEmpty: Function.identity }).flatMap((root) =>
                covers(path, root, cwd) ? [{ subject: `${outer.label} ${root}`, deny: `runs ${subject} on everything under it`, values: { instead: 'add a pattern that selects only what to delete' } }] : [],
            ),
        );
        const args = Option.toArray(invocation.node).flatMap(({ cmd }) => (cmd?.type === 'CallExpr' ? cmd.args.slice(1) : []));
        const emptied = Array.getSomes(args.map((word) => Option.map(Option.all(word.parts.map((part) => (part.type === 'Lit' ? Option.some(part.value) : Option.none()))), Array.join('')))).flatMap((text) => {
            const cut = text.lastIndexOf('/', text.search(WILDCARD)) + 1;
            const folder = path.resolve(Option.getOrElse(invocation.cwd, Function.constant(cwd)), text.slice(0, cut));
            return recursive && removes && WILDCARD.test(text) && !ALPHANUMERIC.test(text.slice(cut)) && covers(path, folder, cwd) ? [{ subject: `${subject} ${text}`, deny: `empties the working folder ${cwd}`, values: eachPath }] : [];
        });
        const judge = (field: Field): readonly Denial[] => {
            const unknown = field.pieces.flatMap((piece) => (piece._tag === 'Unknown' ? [piece.origin._tag] : []));
            const folder = Option.getOrElse(field.text, () => field.prefix.slice(0, field.prefix.lastIndexOf('/'))) || '/';
            const unnamed = Option.isSome(field.text) || !ALPHANUMERIC.test(render(field).slice(field.prefix.lastIndexOf('/') + 1));
            const [first, ...rest] = field.pieces;
            const written = Option.map(Option.all(rest.map((piece) => (piece._tag === 'Text' || piece._tag === 'Wild' ? Option.some(piece.text) : Option.none()))), Array.join(''));
            const below = Option.exists(written, (suffix) => suffix === '' || (suffix.startsWith('/') && suffix.split('/').every((segment) => segment !== '..' && !(segment.startsWith('.') && WILDCARD.test(segment)))));
            return Match.value({ fed: unknown.includes('Input'), temporary: first?._tag === 'Unknown' && isMktemp(first.origin) && below, late: unknown.length > 0, working: unnamed && covers(path, folder, cwd) }).pipe(
                Match.when({ fed: true }, () => swept),
                Match.when({ temporary: true }, () => []),
                Match.when({ late: true }, () => (recursive && covers(path, folder, cwd) ? [{ subject: `${subject} ${render(field)}`, deny: 'deletes a path that expands only when it runs', values: { instead: 'pass the path literally' } }] : [])),
                Match.when({ working: true }, () => [
                    walks ? { subject: `${subject} ${folder}`, deny: 'deletes everything under the working folder', values: { instead: 'add a -name pattern that selects only what to delete' } } : { subject: `${subject} ${folder}`, deny: `${folder === cwd ? 'is' : 'holds'} the working folder`, values: eachPath },
                ]),
                Match.orElse(() => []),
            );
        };
        const own = walks && !sweeps(invocation) ? [] : [...emptied, ...invocation.deletes.flatMap(judge), ...(removes && Array.isReadonlyArrayEmpty(invocation.deletes) ? swept : [])];
        return [...own, ...invocation.inner.flatMap(refuse(path, cwd, walks ? Option.some(invocation) : walker))];
    };

// --- [RULES] ---------------------------------------------------------------------------

const removal: Table = {
    'removal.wide': {
        action: 'Shell',
        decide: (script, { cwd, path }) => Effect.map(script.invocations, (invocations) => invocations.flatMap(refuse(path, cwd, Option.none()))),
    },
    'removal.fed': {
        program: 'xargs',
        decide: (xargs) =>
            Array.take(xargs.inner, 1)
                .filter((inner) => inner.runs(...REMOVERS) && deletesTrees(inner))
                .map((inner) => ({ subject: `xargs ${inner.label}`, deny: 'deletes folders read from standard input, unjudged', values: { instead: 'run find <folder> -name <pattern> -exec rm -r {} +, or name each path to rm' } })),
    },
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { removal };
