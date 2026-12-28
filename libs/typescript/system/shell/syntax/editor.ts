import { Array, Data, Effect, Equal, Function, Match, Number, Option, Order, Predicate, Redacted, Result, String, Struct } from 'effect';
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

const controlOperators = { ';': 'List', '&': 'List', '&&': 'Condition', '||': 'Condition', '|': 'Pipeline', '|&': 'Pipeline' } as const;
const typesAllowedEmpty: ReadonlySet<Node['type']> = new Set(['File', 'CmdSubst', 'ProcSubst', 'CaseItem']);

const escapedStyle = (set: string) => ({ escapes: true, units: new RegExp(globalThis.String.raw`\\\n|\\(?<escaped>[${set}])|(?<plain>[\s\S])`, 'gu'), write: String.replaceAll(new RegExp(`[${set}]`, 'gu'), globalThis.String.raw`\$&`) });
const verbatim = { escapes: false, units: /(?<plain>[\s\S])/gv };
const styles = { Unquoted: escapedStyle(globalThis.String.raw`\s\S`), Double: escapedStyle('$`"\\\\'), Heredoc: escapedStyle('$`\\\\'), Single: { ...verbatim, write: String.replaceAll("'", globalThis.String.raw`'\''`) }, VerbatimHeredoc: { ...verbatim, write: Function.identity<string> } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type ControlOperator = keyof typeof controlOperators;
type Expression = CommandLine.TemplateExpression | Word | WordPart;
type Fragment = Pick<Script, 'source' | 'redacted'>;
type Link = ReturnType<Tree['path']>[number];
type Quoting = { readonly style: keyof typeof styles; readonly placement: 'Part' | 'Argument' | 'Command' };
type Range = readonly [from: number, to: number];
type Refuse = (kind: Extract<ShellError['reason'], { readonly _tag: 'Interpolation' }>['kind'] & Extract<ShellError['reason'], { readonly _tag: 'Edit' }>['kind'], cause?: unknown) => ShellError;
type Replacement = Script | Array.NonEmptyReadonlyArray<CommandLine.Word>;
type Site = { readonly range: Range; readonly isNested: boolean; readonly inHeredoc: boolean; readonly refuse: Refuse };
type Host = { readonly assemble: (text: Fragment) => Effect.Effect<Script, ShellError>; readonly findUsage: (program: string) => Effect.Effect<Option.Option<Usage>, ShellError> };
type Change = { readonly start: number; readonly end: number; readonly fragment: Fragment; readonly sites: readonly Site[] };
type Edit = Result.Result<Array.NonEmptyReadonlyArray<Change>, ShellError>;
type Unit = Pick<Change, 'start' | 'end'> & { readonly container: Lit | SglQuoted; readonly text: string };

type Content = Data.TaggedEnum<{ Words: { readonly words: readonly CommandLine.Word[]; readonly listed: boolean }; Source: { readonly fragment: Fragment; readonly command: boolean } }>;
const Content = Data.taggedEnum<Content>();

class Editor extends Data.Class<{ readonly script: Script }> {
    // --- [INTERPOLATION]

    static readonly interpolate = Effect.fnUntraced(function* (host: Host, origin: Option.Option<Script>, strings: TemplateStringsArray, expressions: readonly Expression[]): Effect.fn.Return<Script, ShellError> {
        const invalid = strings.findIndex(Predicate.isUndefined);
        yield* invalid === -1 ? Effect.void : ShellError.of({ _tag: 'Interpolation', expression: invalid, kind: 'Escape' }, `text ${invalid}`);
        const base = unusedIn(strings);
        const marks = new RegExp(globalThis.String.raw`\+${base}(?<expression>\d+)_`, 'gu');
        const template = strings.reduce((text, part, order) => `${text}+${base}${order - 1}_${part}`);
        const script = yield* Effect.catchReason(host.assemble(textOf(template)), 'ShellError', 'Syntax', (reason, error) => ShellError.of({ ...reason, offset: Option.map(reason.offset, (offset) => template.slice(0, offset).replaceAll(marks, '').length) }, error.subject, error.cause));
        const { tree } = script;
        const leaves = tree.nodes('Lit', 'SglQuoted').map((node) => ({ node, start: tree.start(node), end: tree.end(node) }));
        const changes = Array.fromIterable(template.matchAll(marks)).map(({ 0: mark, index, groups }) => {
            const expression = Number.Number(groups?.['expression']);
            const range = [index, index + mark.length] as const;
            const refuse: Refuse = (kind, cause) => ShellError.of({ _tag: 'Interpolation', expression, kind }, `expression ${expression}`, cause);
            const leaf = Result.fromOption(
                Option.map(
                    Array.findFirst(leaves, ({ start, end }) => start <= range[0] && range[1] <= end),
                    Struct.get('node'),
                ),
                () => refuse('Position'),
            );
            const content = Result.fromOption(
                Option.flatMap(Array.get(expressions, expression), (value) => contentOf(value, origin)),
                () => refuse('Value'),
            );
            return Result.flatMap(Result.all([leaf, content]), ([node, replacement]) => place(script, node, range, replacement, refuse));
        });
        return yield* Editor.#settle(script, yield* Effect.fromResult(Result.all(changes)), host);
    });

    // --- [WORDS]

    replace(target: Word | WordPart | readonly [Word, Word] | Invocation, content: Replacement): Edit {
        const { tree } = this.script;
        return Result.flatMap(this.#spanOf(target), ([first, last]) => {
            const refuse = this.#refuse(first);
            const range: Range = first.type === 'SglQuoted' || first.type === 'DblQuoted' ? [tree.sourceIndex(first.left.offset) + (first.dollar ? 2 : 1), tree.sourceIndex(first.right.offset)] : [tree.start(first), tree.end(last)];
            const placement = Result.flatMap(replacementOf(content, refuse), (replacement) => place(this.script, first, range, replacement, refuse));
            return Result.map(placement, (change) => {
                const crossed = (this.#statement(first)?.redirs ?? []).flatMap((redirect) => {
                    const start = tree.start(redirect);
                    return range[0] < start && start < range[1] ? [wrap(slice(this.script, start, tree.visibleEnd(redirect)), ' ', '')] : [];
                });
                return [{ ...change, fragment: join([change.fragment, ...crossed]) }];
            });
        });
    }

    before(target: Word | Invocation, content: Replacement): Edit {
        return Result.flatMap(this.#spanOf(target), ([word]) => this.#beside(word, content, 'Before'));
    }

    after(target: Word | Invocation, content: Replacement): Edit {
        return Result.flatMap(this.#spanOf(target), ([, word]) => this.#beside(word, content, 'After'));
    }

    assign(target: Stmt | Invocation, name: string, value: CommandLine.Word): Edit {
        return this.#command(target, (stmt) => {
            const { tree, dialect } = this.script;
            const refuse = this.#refuse(stmt);
            const head = stmt.cmd?.type === 'CallExpr' ? stmt.cmd.args[0] : undefined;
            const fragment = Result.flatMap(
                Result.liftPredicate(
                    name,
                    (text) => Scope.identifier.test(text),
                    () => refuse('Value'),
                ),
                () => quote({ style: 'Unquoted', placement: 'Part' }, Content.Words({ words: [value], listed: false }), dialect, refuse),
            );
            return head === undefined ? Result.fail(refuse('Position')) : Result.map(fragment, (text) => Array.make(insert(tree.start(head), wrap(text, `${name}=`, ' '))));
        });
    }

    #beside(word: Word, content: Replacement, side: 'Before' | 'After'): Edit {
        const { tree } = this.script;
        const refuse = this.#refuse(word);
        const start = tree.start(word);
        const end = tree.end(word);
        const [offset, prefix, suffix] = side === 'Before' ? ([start, '', ' '] as const) : ([end, ' ', ''] as const);
        const placement = Result.flatMap(replacementOf(content, refuse), (replacement) => place(this.script, word, [start, end], replacement, refuse, (quoting) => quoting.placement !== 'Part'));
        return Result.map(placement, ({ fragment, sites }) => [{ start: offset, end: offset, fragment: wrap(fragment, prefix, suffix), sites: sites.map((site) => ({ ...site, range: [prefix.length, prefix.length + fragment.source.length] })) }]);
    }

    #spanOf<A extends Node>(target: A | readonly [Word, Word] | Invocation): Result.Result<readonly [A | Word, A | Word], ShellError> {
        const { tree } = this.script;
        const span: Option.Option<readonly [A | Word, A | Word]> = target instanceof Invocation ? target.span : Option.some(isSpan(target) ? target : [target, target]);
        return Result.filterOrFail(
            Result.fromOption(span, () => this.#refuse(tree.syntax)('Position')),
            ([first, last]) => {
                const from = tree.link(first);
                const to = tree.link(last);
                return from !== undefined && from.parent !== null && (first === last || (from.parent === to?.parent && from.prop === to.prop && from.index !== null && to.index !== null && from.index <= to.index));
            },
            ([first]) => this.#refuse(first)('Position'),
        );
    }

    #refuse(node: Node): Refuse {
        const offset = this.script.tree.start(node);
        return (kind, cause) => ShellError.of({ _tag: 'Edit', offset, kind }, `edit at ${offset}`, cause);
    }

    #statement(node: Node): Stmt | undefined {
        return Option.getOrUndefined(Array.findLast(this.script.tree.path(node), (link) => (link.node.type === 'Stmt' && link.node !== node ? Option.some(link.node) : Option.none())));
    }

    // --- [COMMANDS]

    remove(target: Word | readonly [Word, Word] | Redirect | Stmt | Assign | Invocation): Edit {
        const node = target instanceof Invocation ? target.stmt : target;
        return isSpan(node) || node.type !== 'Stmt' ? this.#excise(node) : this.#command(node, (stmt, link) => this.#drop(stmt, link));
    }

    replaceCommand(target: Stmt | Invocation, script: Script): Edit {
        const { tree } = this.script;
        return this.#command(target, (stmt, link) => {
            const end = tree.bodyEnd(stmt);
            return this.#joinable(stmt, link, [replaceRange(tree.start(stmt), end, group(script, link.index !== null)), ...this.#bodies(stmt, end)]);
        });
    }

    precede(target: Stmt | Invocation, operator: ControlOperator, script: Script): Edit {
        return this.#command(target, (stmt, link) => this.#join(stmt, link, operator, script, 'Before'));
    }

    follow(target: Stmt | Invocation, operator: ControlOperator, script: Script): Edit {
        return this.#command(target, (stmt, link) => this.#join(stmt, link, operator, script, 'After'));
    }

    #command(target: Stmt | Invocation, change: (stmt: Stmt, link: Link) => Edit): Edit {
        const stmt = target instanceof Invocation ? target.stmt : target;
        const link = this.script.tree.link(stmt);
        return link === undefined ? Result.fail(this.#refuse(stmt)('Position')) : change(stmt, link);
    }

    #join(stmt: Stmt, link: Link, operator: ControlOperator, script: Script, side: 'Before' | 'After'): Edit {
        const { tree } = this.script;
        const kind = controlOperators[operator];
        const text = `${operator === ';' ? '' : ' '}${operator} `;
        const isBefore = side === 'Before';
        const separates = kind === 'List';
        const pipes = kind === 'Pipeline';
        const isList = stmt.cmd?.type === 'BinaryCmd' && (stmt.cmd.op === BinCmdOperator.AndStmt || stmt.cmd.op === BinCmdOperator.OrStmt);
        const isDetached = !isBefore && separates && Tree.isAsynchronous(stmt);
        const [opened, closed] = (pipes && stmt.negated) || (isList && (isBefore ? !separates : pipes)) ? ['{ ', '; }'] : ['', ''];
        const [opening, closing] = pipes || link.index !== null ? ['', ''] : ['{ ', '; }'];
        const fragment = group(script, separates);
        const before = isBefore ? wrap(fragment, opening, `${text}${opened}`) : textOf(`${opening}${opened}`);
        const after = isBefore ? textOf(`${closed}${closing}`) : wrap(fragment, `${closed}${isDetached ? ' ' : text}`, isDetached ? ';' : closing);
        const head = insert(tree.start(stmt), before);
        const tail = insert(isDetached ? tree.visibleEnd(stmt) : tree.bodyEnd(stmt), after);
        const others = [isBefore ? tail : head].filter((change) => change.fragment.source !== '');
        return this.#joinable(stmt, link, isBefore ? Array.prepend(others, head) : Array.append(others, tail));
    }

    #bodyStart({ hdoc, closePos }: Redirect): number {
        const { tree, source } = this.script;
        const start = hdoc?.start ?? (closePos.line > 0 ? closePos.offset : undefined);
        return start === undefined ? source.length : source.lastIndexOf('\n', tree.sourceIndex(start) - 1) + 1;
    }

    #bodies(node: Node, after: number): readonly Change[] {
        const { tree, source } = this.script;
        const end = tree.visibleEnd(node);
        return tree.heredocs.flatMap((redirect) => {
            const { start, hdoc, closePos } = redirect;
            const from = this.#bodyStart(redirect);
            const to = closePos.line === 0 ? tree.sourceIndex(hdoc?.end ?? 0) : Option.match(String.indexOf(source, '\n', tree.sourceIndex(closePos.offset)), { onNone: () => source.length, onSome: (line) => line + 1 });
            return start >= node.start && tree.start(redirect) < end && from >= after && from < to ? [replaceRange(from, to)] : [];
        });
    }

    #joinable(stmt: Stmt, { index, parent }: Link, changes: Array.NonEmptyReadonlyArray<Change>): Edit {
        const { tree } = this.script;
        const pending = changes.some(({ fragment, start }) => fragment.source.includes('\n') && tree.heredocs.some((redirect) => tree.start(redirect) < start && start < this.#bodyStart(redirect)));
        return (index !== null || parent?.type === 'BinaryCmd') && !pending ? Result.succeed(changes) : Result.fail(this.#refuse(stmt)('Position'));
    }

    #excise(target: Word | readonly [Word, Word] | Redirect | Assign): Edit {
        const { tree } = this.script;
        const [first, last] = isSpan(target) ? target : [target, target];
        const { cmd = null, redirs = [] } = this.#statement(first) ?? {};
        const args = cmd?.type === 'CallExpr' ? cmd.args : [];
        const elements: readonly Node[] = Array.sortWith([...(cmd?.type === 'CallExpr' ? [...cmd.assigns, ...cmd.args] : Array.fromNullishOr(cmd)), ...redirs], Struct.get('start'), Number.Order);
        const from = elements.indexOf(first);
        const to = elements.indexOf(last);
        const removed = elements.slice(from, to + 1);
        const removedNodes = new Set(removed);
        const remaining = args.filter((word) => !removedNodes.has(word));
        const isRun = !isSpan(target) || removed.every((node) => node.type === 'Word');
        const isRemovable = from !== -1 && from <= to && isRun && elements.length > removed.length && (args.length === 0 || remaining.length > 0);
        const before = elements[from - 1];
        const after = elements[to + 1];
        const start = before === undefined ? tree.start(first) : tree.visibleEnd(before);
        const end = before === undefined && after !== undefined ? tree.start(after) : tree.visibleEnd(last);
        const [command] = args;
        const [next] = remaining;
        const quotedCommand = command !== undefined && next !== undefined && removedNodes.has(command) ? this.#asCommand(next) : Result.succeed([]);
        return isRemovable ? Result.map(quotedCommand, (words) => [replaceRange(start, end), ...words, ...removed.flatMap((node) => this.#bodies(node, end))]) : Result.fail(this.#refuse(first)('Position'));
    }

    #asCommand(word: Word): Result.Result<readonly Change[], ShellError> {
        const { tree, dialect } = this.script;
        const refuse = this.#refuse(word);
        const [head] = word.parts;
        const isStatic = (part: WordPart): boolean => part.type === 'SglQuoted' || (part.type === 'Lit' && !part.value.startsWith('~')) || (part.type === 'DblQuoted' && part.parts.every(isStatic));
        const respell = (text: string) => Result.map(quote({ style: 'Unquoted', placement: 'Command' }, Content.Words({ words: [text], listed: true }), dialect, refuse), (fragment) => [replaceRange(tree.start(word), tree.end(word), fragment)]);
        return Option.match(word.parts.every(isStatic) ? this.script.expand(word).text : Option.none(), { onNone: () => (head?.type === 'Lit' && Scope.assignment.test(head.value) ? Result.fail(refuse('Position')) : Result.succeed([])), onSome: respell });
    }

    #drop(stmt: Stmt, { parent, prop }: Link): Edit {
        const { tree, source } = this.script;
        const start = tree.start(stmt);
        const end = tree.visibleEnd(stmt);
        const positionError: Edit = Result.fail(this.#refuse(stmt)('Position'));
        const cut = (low: number, high: number, text = ''): Edit => Result.succeed([replaceRange(low, high, textOf(text)), ...this.#bodies(stmt, high)]);
        const siblings = tree.siblings(stmt);
        const all = Option.getOrElse(siblings, Array.empty<Stmt>);
        const index = all.indexOf(stmt);
        const [from, to] = stmt.comments.reduce<Range>(([low, high], comment) => [Math.min(low, tree.start(comment)), Math.max(high, tree.sourceIndex(comment.end))], [start, end]);
        const opening = source.slice(0, from).lastIndexOf('\n') + 1;
        const newline = source.indexOf('\n', to);
        const closing = newline === -1 ? source.length : newline;
        const adjoins = (low: number, high: number) => !source.slice(low, high).includes('\n');
        const next = Option.map(Array.get(all, index + 1), (after) => tree.start(after)).pipe(Option.filter((point) => adjoins(to, point)));
        const previous = Option.map(Array.get(all, index - 1), (before) => tree.visibleEnd(before)).pipe(Option.filter((point) => adjoins(point, from)));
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
        const local = this.script.tree.link(word) === undefined ? Option.none() : this.#units(word);
        const units = Result.fromOption(
            Option.filter(local, (decoded) => decoded.map(Struct.get('text')).join('') === script.source),
            () => refuse('Position'),
        );
        const requoted = Result.flatMap(units, (outer) => Result.flatMap(edit(new Editor({ script })), (changes) => Result.all(changes.map((change) => this.#requote(word, outer, change)))));
        return Result.flatMap(requoted, (changes) => Array.match(changes.flat(), { onEmpty: () => Result.fail(refuse('Position')), onNonEmpty: (requotedChanges) => Result.succeed(requotedChanges) }));
    }

    #units(word: Word): Option.Option<readonly Unit[]> {
        const { tree, source } = this.script;
        const strips = Option.exists(tree.heredoc(word), (heredoc) => heredoc.strips);
        const containers = Option.all(Tree.unquoted(word).map((part) => (part.type === 'Lit' || part.type === 'SglQuoted' ? Option.some(part) : Option.none())));
        const unitsIn = (container: Lit | SglQuoted) => {
            const origin = tree.start(container) + (container.type === 'SglQuoted' ? 1 : 0);
            return Option.map(quotingAt(this.script, tree.path(container), [origin, origin]), ({ style }) =>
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
        const anchor = Result.fromOption(
            Option.orElse(Array.get(units, start), () => Option.map(Array.last(units), (unit) => ({ ...unit, start: unit.end }))),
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
                const sites = (changes[0]?.sites ?? []).map((site): Site => ({ ...site, range: [0, text.source.length], isNested: true }));
                const rest = runs.slice(1).map((run) => replaceRange(Array.headNonEmpty(run).start, Array.lastNonEmpty(run).end));
                return [{ start: unit.start, end: Option.match(Array.head(runs), { onNone: () => unit.start, onSome: (run) => Array.lastNonEmpty(run).end }), fragment: text, sites }, ...rest];
            });
        });
    }

    // --- [APPLICATION]

    apply(edits: (editor: Editor) => readonly Edit[], host: Host): Effect.Effect<Script, ShellError> {
        return Effect.flatMap(Effect.fromResult(Result.all(edits(this))), (changes) => Editor.#settle(this.script, changes.flat(), host));
    }

    static readonly #settle = Effect.fnUntraced(function* (text: Fragment, changes: readonly Change[], { assemble, findUsage }: Host): Effect.fn.Return<Script, ShellError> {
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
        const { tree } = script;
        const words = sites.length === 0 ? [] : tree.nodes('Word').map((word) => ({ word, start: tree.start(word), end: tree.end(word) }));
        yield* Effect.forEach(
            sites,
            (site) =>
                review(
                    script,
                    site,
                    words.flatMap(({ word, start, end }) => (start <= site.range[1] && site.range[0] <= end ? [word] : [])),
                    findUsage,
                ),
            { discard: true },
        );
        return script;
    });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSpan = (target: Node | readonly [Word, Word]): target is readonly [Word, Word] => Array.isArray(target);
const hasBackquotes = (path: readonly Link[]) => path.some(({ node }) => node.type === 'CmdSubst' && node.backquotes);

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
    const [only] = stmts;
    const isLined = tree.heredocs.length > 0 || tree.nodes('Comment').length > 0;
    const isSingle = only !== undefined && stmts.length === 1 && !isLined && !Tree.isAsynchronous(only) && !only.coprocess && (isListed || (!only.negated && only.cmd?.type !== 'BinaryCmd'));
    const isClosed = Option.exists(Array.last(stmts), (last) => Tree.isAsynchronous(last) || last.semicolon.line > 0);
    const block = isLined ? wrap(script, '{ ', '\n}') : wrap(slice(script, 0, source.trimEnd().length), '{ ', isClosed ? ' }' : '; }');
    return isSingle ? slice(script, tree.start(only), tree.bodyEnd(only)) : block;
};

// --- [CONTENT]

const reveal = (word: CommandLine.Word) => (Redacted.isRedacted(word) ? Redacted.value(word) : word);
const unusedIn = (strings: readonly string[], base = 'expression'): string => (strings.some(String.includes(base)) ? unusedIn(strings, `${base}_`) : base);
const contentOf = (expression: Expression, origin: Option.Option<Script>): Option.Option<Content> =>
    Predicate.hasProperty(expression, 'type')
        ? Option.flatMap(origin, (script) => {
              const { tree } = script;
              const path = tree.path(expression);
              const outer = path.at(expression.type === 'Word' ? -1 : -2)?.node;
              return outer?.type === 'Word' && tree.role(outer) === 'Argument' && !hasBackquotes(path.slice(0, -1)) ? Option.some(Content.Source({ fragment: slice(script, tree.start(expression), tree.end(expression)), command: false })) : Option.none();
          })
        : Option.some(Content.Words({ words: Array.ensure(expression).map((item) => (Predicate.isString(item) || Redacted.isRedacted(item) ? item : `${item}`)), listed: Array.isArray(expression) }));
const replacementOf = (content: Replacement, refuse: Refuse): Result.Result<Content, ShellError> =>
    'tree' in content
        ? content.simpleCommand.pipe(
              Option.filter(({ redirs, comments }) => redirs.length === 0 && comments.length === 0),
              Result.fromOption(() => refuse('Position')),
              Result.map(({ cmd: { args } }) => Content.Source({ fragment: slice(content, content.tree.start(Array.headNonEmpty(args)), content.tree.end(Array.lastNonEmpty(args))), command: true })),
          )
        : Result.succeed(Content.Words({ words: content, listed: content.length !== 1 }));

// --- [QUOTING]

const place = (script: Script, node: Word | WordPart, range: Range, content: Content, refuse: Refuse, allows: (quoting: Quoting) => boolean = Function.constTrue): Result.Result<Change, ShellError> => {
    const path = script.tree.path(node);
    const inHeredoc = path.some(({ prop }) => prop === 'hdoc');
    const quoting = Result.fromOption(Option.filter(quotingAt(script, path, range), allows), () => refuse('Position'));
    const fragment = Result.flatMap(quoting, (allowed) => quote(allowed, content, script.dialect, refuse));
    return Result.map(fragment, (quotedFragment) => ({ start: range[0], end: range[1], fragment: quotedFragment, sites: [{ range: [0, quotedFragment.source.length], isNested: false, inHeredoc, refuse }] }));
};
const quote = ({ style, placement }: Quoting, content: Content, dialect: Dialect, refuse: Refuse): Result.Result<Fragment, ShellError> => {
    const isWhole = placement !== 'Part';
    const spell = (word: CommandLine.Word, index: number) => {
        const text = reveal(word);
        const isHead = placement === 'Command' && index === 0;
        const isAliased = Option.isSome(dialect.expandAlias(text, isHead));
        return Result.map(isHead ? CommandLine.join([word]) : CommandLine.quote(word), (quotedText) => {
            const bare = quotedText === text && (!isWhole || isAliased) ? `'${text}'` : quotedText;
            return textOf(style === 'Unquoted' ? bare : styles[style].write(text), word);
        });
    };
    return Content.$match(content, {
        Source: ({ fragment, command }) => (isWhole && (command || placement === 'Argument') ? Result.succeed(fragment) : Result.fail(refuse('Position'))),
        Words: ({ words, listed }) => {
            const joinedWords = Result.mapBoth(Result.all(words.map(spell)), { onFailure: (cause) => refuse('Value', cause), onSuccess: (fragments) => join(Array.intersperse(fragments, textOf(' '))) });
            return listed && !isWhole ? Result.fail(refuse('Position')) : joinedWords;
        },
    });
};
const quotingAt = ({ tree, dialect, source }: Script, path: readonly Link[], [from, to]: Range): Option.Option<Quoting> => {
    const { node, parent } = path.at(-1) ?? {};
    const inner = node?.type === 'SglQuoted' ? 'Single' : 'Unquoted';
    const quoteStyle = node?.type === 'DblQuoted' || parent?.type === 'DblQuoted' ? 'Double' : inner;
    const isRefused = (node?.type === 'SglQuoted' && node.dollar) || (node?.type === 'Lit' && parent?.type !== 'Word' && parent?.type !== 'DblQuoted') || hasBackquotes(path);
    const enclosing = Array.findLast(path, (link) => (link.node.type === 'Word' && link.parent !== null ? Option.some({ word: link.node, command: link.parent.type === 'CallExpr' && link.index === 0 }) : Option.none()));
    return Option.flatMap(enclosing, ({ word, command }) => {
        const role = tree.role(word);
        const style = role === 'Heredoc' || role === 'VerbatimHeredoc' ? role : quoteStyle;
        const literal = (low: number, high: number) => word.parts.map((part) => (part.type === 'Lit' ? source.slice(Number.clamp(tree.start(part), { minimum: low, maximum: high }), Number.clamp(tree.end(part), { minimum: low, maximum: high })) : '\u0001')).join('');
        const isBraced = dialect.isZsh && dialect.options.braceexpand && /\{[^,\{\}]*$/v.test(literal(tree.start(word), from)) && /^[^,\{\}]*\}/v.test(literal(to, tree.end(word)));
        const isEscaped = /(?<!\\)(?:\\\\)*[$\\]$/v.test(source.slice(tree.start(word), from));
        const isEvaluated = role === 'Evaluated' || role === 'Declared' || (role === 'Regex' && dialect.isZsh);
        const isWhole = role === 'Argument' && style === 'Unquoted' && from <= tree.start(word) && to >= tree.end(word);
        const whole = command ? 'Command' : 'Argument';
        const placement = isWhole ? whole : 'Part';
        return isRefused || isEvaluated || (styles[style].escapes && isEscaped) || (style === 'Unquoted' && isBraced) ? Option.none() : Option.some({ style, placement });
    });
};

// --- [REVIEW]

const review = Effect.fnUntraced(function* (script: Script, { range: [from, to], isNested, inHeredoc, refuse }: Site, touched: readonly Word[], findUsage: Host['findUsage']): Effect.fn.Return<void, ShellError> {
    const { tree, dialect, source } = script;
    const lostDelimiter =
        inHeredoc &&
        !touched.some((word) =>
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
    yield* lostDelimiter ? refuse('Delimiter') : Effect.void;
    yield* isExposed ? refuse('Braces') : Effect.void;
    const code = isNested ? Option.none() : yield* Effect.findFirst(touched, (word) => isCode(script, word, findUsage));
    yield* Option.isSome(code) ? refuse('Position') : Effect.void;
});
const isCode = (script: Script, target: Word, findUsage: Host['findUsage']): Effect.Effect<boolean, ShellError> => {
    const commandWordsOf = (word: Word) => Array.match(script.expand(word).fields, { onEmpty: () => [Field.unknown(Origin.Unsupported())], onNonEmpty: (fields) => fields }).map((field) => new CommandWord({ field, exact: true, node: Option.some(word) }));
    const { tree } = script;
    const parent = tree.link(target)?.parent;
    const outer = parent?.type === 'Assign' ? tree.link(parent)?.parent : undefined;
    const called = parent?.type === 'CallExpr' ? parent.args.flatMap(commandWordsOf) : [];
    const commandWords =
        outer?.type === 'DeclClause'
            ? [CommandWord.of(outer.variant?.value ?? ''), ...outer.args.flatMap(({ name, value }) => Array.fromNullishOr(value).flatMap((word) => commandWordsOf(word).map((commandWord) => (name === null ? commandWord : new CommandWord({ ...commandWord.withPrefix(`${name.value}=`), node: commandWord.node })))))]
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
