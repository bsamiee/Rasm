import { Array, Data, Effect, Equal, Function, Match, Number, Option, Order, Predicate, Record, Redacted, Result, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { type Assign, BinCmdOperator, type Lit, type Node, type Redirect, type SglQuoted, type Stmt, type Word, type WordPart } from 'sh-syntax';
import { Arguments } from '#/analysis/arguments';
import { CommandWord } from '#/analysis/command-word';
import { Invocation } from '#/analysis/invocation';
import { ShellError } from '#/errors';
import { Field } from '#/evaluation/field';
import { Origin } from '#/evaluation/origin';
import { Scope } from '#/evaluation/scope';
import type { Usage } from '#/programs/usage';
import type { Dialect } from '#/syntax/dialect';
import type { Script } from '#/syntax/script';
import { Tree } from '#/syntax/tree';

// --- [VALUES] --------------------------------------------------------------------------

const typesAllowedEmpty: ReadonlySet<Node['type']> = new Set(['File', 'CmdSubst', 'ProcSubst', 'CaseItem']);
const controlOperators = Record.map({ ';': { separates: true, pipes: false }, '&': { separates: true, pipes: false }, '&&': { separates: false, pipes: false }, '||': { separates: false, pipes: false }, '|': { separates: false, pipes: true }, '|&': { separates: false, pipes: true } }, (operator, token) => ({
    ...operator,
    text: `${token === ';' ? '' : ' '}${token} `,
}));
const escapedStyle = (set: string) => ({ escapes: true, units: new RegExp(globalThis.String.raw`\\\n|\\(?<escaped>[${set}])|(?<plain>[\s\S])`, 'gu'), write: String.replaceAll(new RegExp(`[${set}]`, 'gu'), globalThis.String.raw`\$&`) });
const verbatim = { escapes: false, units: /(?<plain>[\s\S])/gv };
const styles = { Unquoted: escapedStyle(globalThis.String.raw`\s\S`), Double: escapedStyle('$`"\\\\'), Heredoc: escapedStyle('$`\\\\'), Single: { ...verbatim, write: String.replaceAll("'", globalThis.String.raw`'\''`) }, VerbatimHeredoc: { ...verbatim, write: Function.identity<string> } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type ControlOperator = keyof typeof controlOperators;
type Refuse = (kind: Extract<ShellError['reason'], { readonly _tag: 'Interpolation' }>['kind'] & Extract<ShellError['reason'], { readonly _tag: 'Edit' }>['kind'], cause?: unknown) => ShellError;
type Fragment = Pick<Script, 'source' | 'redacted'>;
type Replacement = Script | Array.NonEmptyReadonlyArray<CommandLine.Word>;
type Expression = CommandLine.TemplateExpression | Word | WordPart;
type Range = readonly [from: number, to: number];
type Site = { readonly range: Range; readonly isNested: boolean; readonly inHeredoc: boolean; readonly refuse: Refuse };
type Host = { readonly assemble: (text: Fragment) => Effect.Effect<Script, ShellError>; readonly findUsage: (program: string) => Effect.Effect<Option.Option<Usage>, ShellError> };
type Change = { readonly start: number; readonly end: number; readonly fragment: Fragment; readonly sites: readonly Site[] };
type Edit = Result.Result<Array.NonEmptyReadonlyArray<Change>, ShellError>;
type Unit = Pick<Change, 'start' | 'end'> & { readonly container: Lit | SglQuoted; readonly text: string };
type Quoting = { readonly style: keyof typeof styles; readonly isWhole: boolean; readonly isCommand: boolean };
type Content = Data.TaggedEnum<{ Words: { readonly words: readonly CommandLine.Word[]; readonly listed: boolean }; Source: { readonly fragment: Fragment; readonly command: boolean } }>;
const Content = Data.taggedEnum<Content>();

class Editor extends Data.Class<{ readonly script: Script }> {
    static readonly interpolate = Effect.fnUntraced(function* (host: Host, origin: Option.Option<Script>, strings: TemplateStringsArray, expressions: readonly Expression[]): Effect.fn.Return<Script, ShellError> {
        const invalid = strings.findIndex(Predicate.isUndefined);
        yield* invalid === -1 ? Effect.void : ShellError.of({ _tag: 'Interpolation', expression: invalid, kind: 'Escape' }, `text ${invalid}`);
        const base = unusedIn(strings);
        const marks = new RegExp(globalThis.String.raw`\+${base}(?<expression>\d+)_`, 'gu');
        const template = strings.reduce((text, part, order) => `${text}+${base}${order - 1}_${part}`);
        const script = yield* Effect.catchReason(host.assemble(textOf(template)), 'ShellError', 'Syntax', (reason, error) => ShellError.of({ ...reason, offset: Option.map(reason.offset, (offset) => template.slice(0, offset).replaceAll(marks, '').length) }, error.subject, error.cause));
        const { tree } = script;
        const leaves = [...tree.nodes('Lit'), ...tree.nodes('SglQuoted')];
        const changes = Array.fromIterable(template.matchAll(marks)).map(({ 0: mark, index, groups }) => {
            const expression = Number.Number(groups?.['expression']);
            const range = [index, index + mark.length] as const;
            const refuse: Refuse = (kind, cause) => ShellError.of({ _tag: 'Interpolation', expression, kind }, `expression ${expression}`, cause);
            const leaf = Result.fromOption(
                Array.findFirst(leaves, (node) => tree.start(node) <= range[0] && range[1] <= tree.sourceIndex(node.end)),
                () => refuse('Position'),
            );
            const content = Result.fromOption(
                Option.flatMap(Array.get(expressions, expression), (value) => contentOf(value, origin)),
                () => refuse('Value'),
            );
            return Result.flatMap(Result.all([leaf, content]), ([node, replacement]) => place(script, node, range, replacement, refuse));
        });
        return yield* Editor.settle(textOf(template), yield* Effect.fromResult(Result.all(changes)), host);
    });

    // --- [WORDS]

    replace(target: Word | WordPart | readonly [Word, Word] | Invocation, content: Replacement): Edit {
        const { tree } = this.script;
        return Result.flatMap(this.#spanOf(target), ([first, last]) => {
            const refuse = this.#refuse(first);
            const from = tree.links.get(first);
            const to = tree.links.get(last);
            const isRun = from !== undefined && from.parent !== null && (first === last || (from.parent === to?.parent && from.prop === to.prop && from.index !== null && to.index !== null && from.index <= to.index));
            const range = [tree.start(first), tree.end(last)] as const;
            const crossed = this.#statement(first)
                .flatMap(({ redirs }) => redirs)
                .filter((redirect) => tree.start(redirect) > range[0] && tree.start(redirect) < range[1])
                .map((redirect) => wrap(slice(this.script, tree.start(redirect), tree.visibleEnd(redirect)), ' ', ''));
            const placement = Result.flatMap(isRun ? replacementOf(content, refuse) : Result.fail(refuse('Position')), (replacement) => place(this.script, first, range, replacement, refuse));
            return Result.map(placement, (change) => [{ ...change, fragment: join([change.fragment, ...crossed]) }]);
        });
    }

    before(target: Word | Invocation, content: Replacement): Edit {
        return Result.flatMap(this.#spanOf(target), ([word]) => this.#beside(word, content, [this.script.tree.start(word), '', ' ']));
    }

    after(target: Word | Invocation, content: Replacement): Edit {
        return Result.flatMap(this.#spanOf(target), ([, word]) => this.#beside(word, content, [this.script.tree.end(word), ' ', '']));
    }

    assign(target: Stmt | Invocation, name: string, value: CommandLine.Word): Edit {
        const stmt = statementOf(target);
        const refuse = this.#refuse(stmt);
        const [head] = stmt.cmd?.type === 'CallExpr' ? stmt.cmd.args : [];
        const quotedValue = Scope.identifier.test(name) ? quote({ style: 'Unquoted', isWhole: false, isCommand: false }, Content.Words({ words: [value], listed: false }), this.script.dialect, refuse) : Result.fail(refuse('Value'));
        return head === undefined ? Result.fail(refuse('Position')) : Result.map(quotedValue, (fragment) => [insert(this.script.tree.start(head), wrap(fragment, `${name}=`, ' '))]);
    }

    #beside(word: Word, content: Replacement, [offset, prefix, suffix]: readonly [offset: number, prefix: string, suffix: string]): Edit {
        const { tree } = this.script;
        const refuse = this.#refuse(word);
        const placement = Result.flatMap(replacementOf(content, refuse), (replacement) => place(this.script, word, [tree.start(word), tree.end(word)], replacement, refuse));
        const isWhole = Option.exists(quotingAt(this.script, word, [tree.start(word), tree.end(word)]), (quoting) => quoting.isWhole);
        return Result.map(isWhole ? placement : Result.fail(refuse('Position')), ({ fragment, sites }) => [{ start: offset, end: offset, fragment: wrap(fragment, prefix, suffix), sites: sites.map((site) => ({ ...site, range: [prefix.length, prefix.length + fragment.source.length] })) }]);
    }

    #spanOf<A extends Node>(target: A | readonly [Word, Word] | Invocation): Result.Result<readonly [A | Word, A | Word], ShellError> {
        const span = target instanceof Invocation ? target.span : Option.some(isSpan(target) ? target : ([target, target] as const));
        return Result.fromOption(span, () => this.#refuse(this.script.tree.syntax)('Position'));
    }

    #refuse(node: Node): Refuse {
        const offset = this.script.tree.start(node);
        return (kind, cause) => ShellError.of({ _tag: 'Edit', offset, kind }, `edit at ${offset}`, cause);
    }

    #statement(node: Node): readonly Stmt[] {
        const outer = this.script.tree.path(node).flatMap((link) => (link.node.type === 'Stmt' && link.node !== node ? [link.node] : []));
        return outer.slice(-1);
    }

    // --- [COMMANDS]

    remove(target: Word | readonly [Word, Word] | Redirect | Stmt | Assign | Invocation): Edit {
        const node = target instanceof Invocation ? target.stmt : target;
        return isSpan(node) || node.type !== 'Stmt' ? this.#excise(node) : this.#drop(node);
    }

    replaceCommand(target: Stmt | Invocation, script: Script): Edit {
        const { tree } = this.script;
        const stmt = statementOf(target);
        const end = tree.bodyEnd(stmt);
        return this.#settle(stmt, [replaceRange(tree.start(stmt), end, group(script, Option.isSome(tree.siblings(stmt)))), ...this.#bodies(stmt, end)], [tree.start(stmt)]);
    }

    precede(target: Stmt | Invocation, operator: ControlOperator, script: Script): Edit {
        return this.#join(statementOf(target), operator, script, true);
    }

    follow(target: Stmt | Invocation, operator: ControlOperator, script: Script): Edit {
        return this.#join(statementOf(target), operator, script, false);
    }

    #join(stmt: Stmt, operator: ControlOperator, script: Script, isBefore: boolean): Edit {
        const { tree } = this.script;
        const { text, separates, pipes } = controlOperators[operator];
        const isList = stmt.cmd?.type === 'BinaryCmd' && (stmt.cmd.op === BinCmdOperator.AndStmt || stmt.cmd.op === BinCmdOperator.OrStmt);
        const isDetached = !isBefore && separates && Tree.isAsynchronous(stmt);
        const [opened, closed] = (pipes && stmt.negated) || (isList && (isBefore ? !separates : pipes)) ? ['{ ', '; }'] : ['', ''];
        const [opening, closing] = pipes || Option.isSome(tree.siblings(stmt)) ? ['', ''] : ['{ ', '; }'];
        const fragment = group(script, separates);
        const before = isBefore ? wrap(fragment, opening, `${text}${opened}`) : textOf(`${opening}${opened}`);
        const after = isBefore ? textOf(`${closed}${closing}`) : wrap(fragment, `${closed}${isDetached ? ' ' : text}`, isDetached ? ';' : closing);
        const head = insert(tree.start(stmt), before);
        const tail = insert(isDetached ? tree.visibleEnd(stmt) : tree.bodyEnd(stmt), after);
        const others = [isBefore ? tail : head].filter((change) => change.fragment.source !== '');
        const changes = isBefore ? Array.prepend(others, head) : Array.append(others, tail);
        return this.#settle(stmt, changes, changes.map(Struct.get('start')));
    }

    #bodies(node: Node, after: number): readonly Change[] {
        const { tree, source } = this.script;
        return tree.heredocs.flatMap(({ start, hdoc }) => {
            const [from, to] = hdoc === null ? [-1, -1] : [tree.start(hdoc), tree.sourceIndex(hdoc.end)];
            return start >= node.start && tree.sourceIndex(start) < tree.visibleEnd(node) && from >= after ? [replaceRange(from, to + (source[to] === '\n' ? 1 : 0))] : [];
        });
    }

    #settle(stmt: Stmt, changes: Array.NonEmptyReadonlyArray<Change>, points: readonly number[]): Edit {
        const { tree } = this.script;
        const isJoined = Option.isSome(tree.siblings(stmt)) || Option.exists(tree.parent(stmt), ({ type }) => type === 'BinaryCmd');
        const isPending = changes.some(({ fragment }) => fragment.source.includes('\n')) && points.some((point) => tree.heredocs.some(({ start, hdoc }) => tree.sourceIndex(start) < point && hdoc !== null && tree.start(hdoc) > point));
        return isJoined && !isPending ? Result.succeed(changes) : Result.fail(this.#refuse(stmt)('Position'));
    }

    #excise(target: Word | readonly [Word, Word] | Redirect | Assign): Edit {
        const { tree } = this.script;
        const [first, last] = isSpan(target) ? target : [target, target];
        const [{ cmd, redirs } = { cmd: null, redirs: [] }] = this.#statement(first);
        const args = cmd?.type === 'CallExpr' ? cmd.args : [];
        const elements: readonly Node[] = Array.sortWith([...(cmd?.type === 'CallExpr' ? [...cmd.assigns, ...cmd.args] : Array.fromNullishOr(cmd)), ...redirs], Struct.get('start'), Number.Order);
        const from = elements.indexOf(first);
        const to = elements.indexOf(last);
        const removed = elements.slice(from, to + 1);
        const remaining = args.filter((word) => !removed.includes(word));
        const isRun = !isSpan(target) || removed.every((node) => node.type === 'Word');
        const isRemovable = from !== -1 && from <= to && isRun && elements.length > removed.length && (args.length === 0 || remaining.length > 0);
        const before = elements[from - 1];
        const after = elements[to + 1];
        const start = before === undefined ? tree.start(first) : tree.visibleEnd(before);
        const end = before === undefined && after !== undefined ? tree.start(after) : tree.visibleEnd(last);
        const quotedCommand = Result.all(args[0] !== undefined && removed.includes(args[0]) ? remaining.slice(0, 1).map((word) => this.#asCommand(word)) : []);
        return isRemovable ? Result.map(quotedCommand, (words) => [replaceRange(start, end), ...words.flat(), ...removed.flatMap((node) => this.#bodies(node, end))]) : Result.fail(this.#refuse(first)('Position'));
    }

    #asCommand(word: Word): Result.Result<readonly Change[], ShellError> {
        const { tree, dialect } = this.script;
        const refuse = this.#refuse(word);
        const [head] = word.parts;
        const isStatic = (part: WordPart): boolean => part.type === 'SglQuoted' || (part.type === 'Lit' && !part.value.startsWith('~')) || (part.type === 'DblQuoted' && part.parts.every(isStatic));
        const respell = (text: string) => Result.map(quote({ style: 'Unquoted', isWhole: true, isCommand: true }, Content.Words({ words: [text], listed: true }), dialect, refuse), (fragment) => [replaceRange(tree.start(word), tree.end(word), fragment)]);
        return Option.match(word.parts.every(isStatic) ? this.script.expand(word).text : Option.none(), { onNone: () => (head?.type === 'Lit' && Scope.assignment.test(head.value) ? Result.fail(refuse('Position')) : Result.succeed([])), onSome: respell });
    }

    #drop(stmt: Stmt): Edit {
        const { tree, source } = this.script;
        const { parent = null, prop = null } = tree.links.get(stmt) ?? {};
        const start = tree.start(stmt);
        const end = tree.visibleEnd(stmt);
        const positionError: Edit = Result.fail(this.#refuse(stmt)('Position'));
        const cut = (low: number, high: number, text = ''): Edit => Result.succeed([replaceRange(low, high, textOf(text)), ...this.#bodies(stmt, high)]);
        const siblings = tree.siblings(stmt);
        const all = Option.getOrElse(siblings, Array.empty<Stmt>);
        const [from, to] = stmt.comments.reduce<Range>(([low, high], comment) => [Math.min(low, tree.start(comment)), Math.max(high, tree.sourceIndex(comment.end))], [start, end]);
        const opening = source.slice(0, from).lastIndexOf('\n') + 1;
        const newline = source.indexOf('\n', to);
        const closing = newline === -1 ? source.length : newline;
        const adjoins = (low: number, high: number) => !source.slice(low, high).includes('\n');
        const next = Option.filter(
            Option.map(Array.get(all, all.indexOf(stmt) + 1), (after) => tree.start(after)),
            (point) => adjoins(to, point),
        );
        const previous = Option.filter(
            Option.map(Array.get(all, all.indexOf(stmt) - 1), (before) => tree.visibleEnd(before)),
            (point) => adjoins(point, from),
        );
        const isOwned = source.slice(opening, from).trim() === '' && source.slice(to, closing).trim() === '';
        return Match.value({ parent, prop, listed: Option.isSome(siblings), sole: all.length === 1, requiresStatement: !typesAllowedEmpty.has(parent?.type ?? 'File'), owned: isOwned }).pipe(
            Match.withReturnType<Edit>(),
            Match.when({ parent: { type: 'BinaryCmd' }, prop: 'x' }, (link) => cut(start, link.parent.y === null ? end : tree.start(link.parent.y))),
            Match.when({ parent: { type: 'BinaryCmd' }, prop: 'y' }, (link) => cut(link.parent.x === null ? start : tree.visibleEnd(link.parent.x), end)),
            Match.whenOr({ listed: false }, { sole: true, parent: { type: 'WhileClause' }, prop: 'cond' }, () => positionError),
            Match.when({ sole: true, requiresStatement: true }, () => cut(start, tree.bodyEnd(stmt), ':')),
            Match.when({ owned: true }, () => cut(opening, Math.min(closing + 1, source.length))),
            Match.orElse(() =>
                cut(
                    Option.isSome(next) ? from : Option.getOrElse(previous, () => from),
                    Option.getOrElse(next, () => to),
                ),
            ),
        );
    }

    // --- [NESTING]

    editNested(word: Word, script: Script, edit: (editor: Editor) => Edit): Edit {
        const refuse = this.#refuse(word);
        const inner = edit(new Editor({ script }));
        const requoted = Result.flatMap(Result.all([Result.fromOption(this.#units(word), () => refuse('Position')), inner]), ([units, changes]) => Result.all(changes.map((change) => this.#requote(word, units, change))));
        return Result.flatMap(requoted, (changes) => Array.match(changes.flat(), { onEmpty: () => Result.fail(refuse('Position')), onNonEmpty: (requotedChanges) => Result.succeed(requotedChanges) }));
    }

    #units(word: Word): Option.Option<readonly Unit[]> {
        const { tree, source } = this.script;
        const strips = Option.exists(tree.heredoc(word), (heredoc) => heredoc.strips);
        const containers = Option.all(Tree.unquoted(word).map((part) => (part.type === 'Lit' || part.type === 'SglQuoted' ? Option.some(part) : Option.none())));
        const unitsIn = (container: Lit | SglQuoted) => {
            const origin = tree.start(container) + (container.type === 'SglQuoted' ? 1 : 0);
            return Option.map(quotingAt(this.script, container, [origin, origin]), ({ style }) =>
                Array.fromIterable(container.value.matchAll(styles[style].units)).map((match): Unit => ({ start: origin + match.index, end: origin + match.index + match[0].length, container, text: match.groups?.['escaped'] ?? match.groups?.['plain'] ?? '' })),
            );
        };
        return Option.map(
            Option.flatMap(containers, (parts) => Option.all(parts.map(unitsIn))),
            (unitGroups) => {
                const [, strippedUnits] = Array.mapAccum(unitGroups.flat(), true, (isOpening, unit) => (strips && isOpening && unit.text === '\t' ? [true, { ...unit, text: '' }] : [source[unit.end - 1] === '\n', unit]));
                return strippedUnits.flatMap((unit) => unit.text.split('').map((text) => ({ ...unit, text })));
            },
        );
    }

    #requote(word: Word, units: readonly Unit[], { start, end, fragment }: Change): Result.Result<readonly Change[], ShellError> {
        const refuse = this.#refuse(word);
        const coveredUnits = units.slice(start, end);
        const last = Option.map(Array.last(units), (unit) => ({ ...unit, start: unit.end }));
        const anchor = Result.fromOption(
            Option.orElse(Array.get(units, start), () => last),
            () => refuse('Position'),
        );
        const cuts = Array.dedupe(Array.sort([0, ...fragment.redacted.flatMap((span) => [span.start, span.end]), fragment.source.length], Number.Order));
        const pieces = Array.window(cuts, 2).map(([from, to]) => {
            const { source, redacted } = slice(fragment, from, to);
            return redacted[0] === undefined ? source : Redacted.make(source, { label: redacted[0].secret.label });
        });
        return Result.flatMap(anchor, (unit) => {
            const placements = Result.all(pieces.map((piece) => place(this.script, unit.container, [unit.start, unit.start], Content.Words({ words: [piece], listed: false }), refuse)));
            const runs = Array.isReadonlyArrayNonEmpty(coveredUnits) ? Array.groupWith(coveredUnits, (left, right) => left.container === right.container) : [];
            return Result.map(placements, (changes) => {
                const text = join(changes.map(Struct.get('fragment')));
                const sites = changes
                    .flatMap(Struct.get('sites'))
                    .slice(0, 1)
                    .map((site): Site => ({ ...site, range: [0, text.source.length], isNested: true }));
                const rest = runs.slice(1).map((run) => replaceRange(Array.headNonEmpty(run).start, Array.lastNonEmpty(run).end));
                return [{ start: unit.start, end: Option.match(Array.head(runs), { onNone: () => unit.start, onSome: (run) => Array.lastNonEmpty(run).end }), fragment: text, sites }, ...rest];
            });
        });
    }

    // --- [APPLICATION]

    static readonly settle = Effect.fnUntraced(function* (text: Fragment, changes: readonly Change[], { assemble, findUsage }: Host): Effect.fn.Return<Script, ShellError> {
        const distinct = Array.dedupeWith(changes, (left, right) => left.start === right.start && left.end === right.end && Equal.equals(left.fragment, right.fragment));
        const ordered = Array.sort(distinct, Order.Struct({ start: Number.Order, end: Number.Order }));
        const overlap = Array.findFirst(Array.window(ordered, 2), ([left, right]) => right.start < left.end);
        yield* Option.match(overlap, { onNone: () => Effect.void, onSome: ([left, right]) => ShellError.of({ _tag: 'Edit', offset: right.start, kind: 'Overlap' }, `edits at ${left.start} and ${right.start}`) });
        const [{ cursor: rest }, pieces] = Array.mapAccum(ordered, { cursor: 0, outputLength: 0 }, ({ cursor, outputLength }, { start, end, fragment, sites }) => {
            const [hidden] = slice(text, start, end).redacted;
            const replacement = hidden === undefined || fragment.redacted.length > 0 || fragment.source === '' ? fragment : textOf(fragment.source, hidden.secret);
            const offset = outputLength + start - cursor;
            return [
                { cursor: end, outputLength: offset + fragment.source.length },
                { fragment: join([slice(text, cursor, start), replacement]), sites: sites.map((site): Site => ({ ...site, range: [site.range[0] + offset, site.range[1] + offset] })) },
            ];
        });
        const sites = pieces.flatMap(Struct.get('sites'));
        const enclosed = Array.findFirst(sites, Struct.get('inHeredoc'));
        const script = yield* Effect.catchReason(assemble(join([...pieces.map(Struct.get('fragment')), slice(text, rest, text.source.length)])), 'ShellError', 'Syntax', (_, error) => Option.match(enclosed, { onNone: () => error, onSome: ({ refuse }) => refuse('Delimiter', error) }));
        yield* Effect.forEach(sites, (site) => review(script, site, findUsage), { discard: true });
        return script;
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSpan = (target: Node | readonly [Word, Word]): target is readonly [Word, Word] => Array.isArray(target);
const hasBackquotes = (links: ReturnType<Tree['path']>) => links.some(({ node }) => node.type === 'CmdSubst' && node.backquotes);
const statementOf = (target: Stmt | Invocation): Stmt => (target instanceof Invocation ? target.stmt : target);

// --- [FRAGMENTS]

const textOf = (source: string, word: unknown = source): Fragment => ({ source, redacted: Redacted.isRedacted(word) ? [{ start: 0, end: source.length, secret: word }] : [] });
const replaceRange = (start: number, end: number, fragment = textOf('')): Change => ({ start, end, fragment, sites: [] });
const insert = (offset: number, fragment: Fragment): Change => replaceRange(offset, offset, fragment);
const slice = ({ source, redacted }: Fragment, start: number, end: number): Fragment => ({ source: source.slice(start, end), redacted: redacted.map((span) => ({ ...span, start: Math.max(span.start, start) - start, end: Math.min(span.end, end) - start })).filter((span) => span.start < span.end) });
const join = (fragments: readonly Fragment[]): Fragment => {
    const [, shifted] = Array.mapAccum(fragments, 0, (offset, { source, redacted }) => [offset + source.length, redacted.map((span) => ({ ...span, start: span.start + offset, end: span.end + offset }))]);
    return { source: fragments.map(Struct.get('source')).join(''), redacted: shifted.flat() };
};
const wrap = (fragment: Fragment, prefix: string, suffix: string): Fragment => join([textOf(prefix), fragment, textOf(suffix)]);
const group = (script: Script, isListed: boolean): Fragment => {
    const { tree, source } = script;
    const { stmts } = tree.syntax;
    const [only, ...others] = stmts;
    const isLined = tree.heredocs.length > 0 || tree.nodes('Comment').length > 0;
    const isSingle = only !== undefined && others.length === 0 && !isLined && !Tree.isAsynchronous(only) && !only.coprocess && (isListed || (!only.negated && only.cmd?.type !== 'BinaryCmd'));
    const isClosed = Option.exists(Array.last(stmts), (last) => Tree.isAsynchronous(last) || last.semicolon.line > 0);
    const block = isLined ? wrap(script, '{ ', '\n}') : wrap(slice(script, 0, source.trimEnd().length), '{ ', isClosed ? ' }' : '; }');
    return isSingle ? slice(script, tree.start(only), tree.bodyEnd(only)) : block;
};

// --- [CONTENT]

const reveal = (word: CommandLine.Word) => (Redacted.isRedacted(word) ? Redacted.value(word) : word);
const unusedIn = (strings: readonly string[], base = 'expression'): string => (strings.some(String.includes(base)) ? unusedIn(strings, `${base}_`) : base);
const contentOf = (expression: Expression, origin: Option.Option<Script>): Option.Option<Content> => {
    const splice = (node: Word | WordPart) =>
        Option.flatMap(origin, (script) => {
            const { tree } = script;
            const path = tree.path(node);
            const outer = path.at(node.type === 'Word' ? -1 : -2)?.node;
            const isQuoted = hasBackquotes(path.slice(0, -1));
            return outer?.type === 'Word' && tree.role(outer) === 'Argument' && !isQuoted ? Option.some(Content.Source({ fragment: slice(script, tree.start(node), tree.sourceIndex(node.end)), command: false })) : Option.none();
        });
    const words = (values: CommandLine.TemplateExpression) => Content.Words({ words: Array.ensure(values).map((item) => (Predicate.isString(item) || Redacted.isRedacted(item) ? item : `${item}`)), listed: Array.isArray(values) });
    return Predicate.hasProperty(expression, 'type') ? splice(expression) : Option.some(words(expression));
};
const replacementOf = (content: Replacement, refuse: Refuse): Result.Result<Content, ShellError> => {
    const spliceScript = (script: Script) => {
        const plain = Option.filter(script.simpleCommand, ({ redirs, comments, coprocess }) => redirs.length === 0 && comments.length === 0 && !coprocess);
        const args = Option.match(plain, { onNone: (): readonly Word[] => [], onSome: ({ cmd }) => (cmd?.type === 'CallExpr' ? cmd.args : []) });
        return Array.match(args, { onEmpty: () => Result.fail(refuse('Position')), onNonEmpty: (words) => Result.succeed(Content.Source({ fragment: slice(script, script.tree.start(Array.headNonEmpty(words)), script.tree.sourceIndex(Array.lastNonEmpty(words).end)), command: true })) });
    };
    return 'tree' in content ? spliceScript(content) : Result.succeed(Content.Words({ words: content, listed: content.length !== 1 }));
};

// --- [QUOTING]

const place = (script: Script, node: Word | WordPart, range: Range, content: Content, refuse: Refuse): Result.Result<Change, ShellError> => {
    const inHeredoc = script.tree.path(node).some((link) => link.node.type === 'Word' && Option.isSome(script.tree.heredoc(link.node)));
    const quoting = Result.fromOption(quotingAt(script, node, range), () => refuse('Position'));
    const fragment = Result.flatMap(quoting, (allowed) => quote(allowed, content, script.dialect, refuse));
    return Result.map(fragment, (quotedFragment) => ({ start: range[0], end: range[1], fragment: quotedFragment, sites: [{ range: [0, quotedFragment.source.length], isNested: false, inHeredoc, refuse }] }));
};
const quote = ({ style, isWhole, isCommand }: Quoting, content: Content, dialect: Dialect, refuse: Refuse): Result.Result<Fragment, ShellError> => {
    const spell = (word: CommandLine.Word, index: number) => {
        const text = reveal(word);
        const isHead = isCommand && index === 0;
        const isAliased = Option.isSome(dialect.expandAlias(text, isHead));
        return Result.map(isHead ? CommandLine.join([word]) : CommandLine.quote(word), (quotedText) => {
            const bare = quotedText === text && (!isWhole || isAliased) ? `'${text}'` : quotedText;
            return textOf(style === 'Unquoted' ? bare : styles[style].write(text), word);
        });
    };
    return Content.$match(content, {
        Source: ({ fragment, command }) => (isWhole && (command || !isCommand) ? Result.succeed(fragment) : Result.fail(refuse('Position'))),
        Words: ({ words, listed }) => {
            const joinedWords = Result.mapBoth(Result.all(words.map(spell)), { onFailure: (cause) => refuse('Value', cause), onSuccess: (fragments) => join(Array.intersperse(fragments, textOf(' '))) });
            return listed && !isWhole ? Result.fail(refuse('Position')) : joinedWords;
        },
    });
};
const quotingAt = ({ tree, dialect, source }: Script, node: Word | WordPart, [from, to]: Range): Option.Option<Quoting> => {
    const path = tree.path(node);
    const parent = path.at(-2)?.node;
    const leaf = path.at(-1)?.node;
    const inner = leaf?.type === 'SglQuoted' ? 'Single' : 'Unquoted';
    const quoteStyle = leaf?.type === 'DblQuoted' || parent?.type === 'DblQuoted' ? 'Double' : inner;
    const isRefused = (leaf?.type === 'SglQuoted' && leaf.dollar) || (leaf?.type === 'Lit' && parent?.type !== 'Word' && parent?.type !== 'DblQuoted') || hasBackquotes(path);
    const enclosing = Array.findLast(path, (link) => (link.node.type === 'Word' && link.parent !== null ? Option.some({ ...link, node: link.node }) : Option.none()));
    return Option.flatMap(enclosing, ({ node: word, parent: outer, index }) => {
        const role = tree.role(word);
        const style = role === 'Heredoc' || role === 'VerbatimHeredoc' ? role : quoteStyle;
        const literal = (low: number, high: number) => word.parts.map((part) => (part.type === 'Lit' ? source.slice(Number.clamp(tree.start(part), { minimum: low, maximum: high }), Number.clamp(tree.end(part), { minimum: low, maximum: high })) : '\u0001')).join('');
        const isBraced = dialect.isZsh && dialect.options.braceexpand && /\{[^,\{\}]*$/v.test(literal(tree.start(word), from)) && /^[^,\{\}]*\}/v.test(literal(to, tree.end(word)));
        const isEscaped = /(?<!\\)(?:\\\\)*[$\\]$/v.test(source.slice(tree.start(word), from));
        const isEvaluated = role === 'Evaluated' || role === 'Declared' || (role === 'Regex' && dialect.isZsh);
        const isWhole = role === 'Argument' && style === 'Unquoted' && from <= tree.start(word) && to >= tree.end(word);
        return isRefused || isEvaluated || (styles[style].escapes && isEscaped) || (style === 'Unquoted' && isBraced) ? Option.none() : Option.some({ style, isWhole, isCommand: isWhole && outer?.type === 'CallExpr' && index === 0 });
    });
};

// --- [REVIEW]

const review = Effect.fnUntraced(function* (script: Script, { range: [from, to], isNested, inHeredoc, refuse }: Site, findUsage: Host['findUsage']): Effect.fn.Return<void, ShellError> {
    const { tree, dialect, source } = script;
    const touched = tree.nodes('Word').filter((word) => tree.start(word) <= to && from <= tree.sourceIndex(word.end));
    const isClosed = touched.some((word) =>
        Option.exists(tree.heredoc(word), ({ redirect, strips }) => {
            const lines = source.slice(tree.start(word), tree.end(word)).split('\n').slice(0, -1);
            const isTabbed = source.slice(from, to + 1).includes('\n\t') || (source[from] === '\t' && /^\t*$/v.test(source.slice(source.lastIndexOf('\n', from - 1) + 1, from)));
            const delimiter = Option.flatMap(Option.fromNullOr(redirect.word), (closing) => script.expand(closing).text);
            return tree.start(word) <= from && to <= tree.end(word) && !(strips && isTabbed) && Option.exists(delimiter, (closing) => !lines.some((line) => (strips ? line.replace(/^\t+/v, '') : line) === closing));
        }),
    );
    const isExposed = touched
        .flatMap((word) => dialect.quotesExpandingBraces(word.parts))
        .some(({ quoted }) => {
            const start = tree.start(quoted);
            const end = tree.end(quoted);
            const body = source.slice(start, end);
            return start <= from && to <= end && /,|\.\./v.test(body.slice(body.indexOf('{'), body.lastIndexOf('}') + 1));
        });
    const code = isNested ? Option.none() : yield* Effect.findFirst(touched, (word) => isCode(script, word, findUsage));
    const refusal = Array.findFirst([{ kind: 'Delimiter', holds: inHeredoc && !isClosed } as const, { kind: 'Braces', holds: isExposed } as const, { kind: 'Position', holds: Option.isSome(code) } as const], Struct.get('holds'));
    yield* Option.match(refusal, { onNone: () => Effect.void, onSome: ({ kind }) => refuse(kind) });
});
const isCode = (script: Script, target: Word, findUsage: Host['findUsage']): Effect.Effect<boolean, ShellError> => {
    const commandWordsOf = (word: Word) => Array.match(script.expand(word).fields, { onEmpty: () => [Field.unknown(Origin.Unsupported())], onNonEmpty: (fields) => fields }).map((field) => new CommandWord({ field, exact: true, node: Option.some(word) }));
    const [outer, parent] = script.tree
        .path(target)
        .slice(-3, -1)
        .map(({ node }) => node);
    const called = parent?.type === 'CallExpr' ? parent.args.flatMap(commandWordsOf) : [];
    const commandWords =
        outer?.type === 'DeclClause'
            ? [CommandWord.of(outer.variant?.value ?? ''), ...outer.args.flatMap(({ name, value }) => Array.fromNullishOr(value).flatMap((word) => commandWordsOf(word).map((commandWord) => (name === null ? commandWord : new CommandWord({ ...commandWord.after(`${name.value}=`), node: commandWord.node })))))]
            : called;
    const holds = ({ node }: CommandWord) => Option.exists(node, (word) => word === target);
    const evaluates = Effect.fnUntraced(function* (words: readonly CommandWord[]): Effect.fn.Return<boolean, ShellError> {
        const program = Option.getOrElse(Option.flatMap(Array.head(words), Struct.get('program')), () => '');
        const { code, commands, flags } = Arguments.parse(yield* findUsage(program), words, Field.known('/'));
        const isAttached = flags.some(({ word, values }) => holds(word) && values.some((value) => code.includes(value)));
        return code.some(holds) || isAttached || Option.isSome(yield* Effect.findFirst(commands.filter(Array.some(holds)), (command) => evaluates(command)));
    });
    return commandWords.length === 0 ? Effect.succeed(false) : evaluates(commandWords);
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Editor };
