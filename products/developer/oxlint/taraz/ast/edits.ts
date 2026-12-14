import type { ESTree, FixFn, SourceCode, Variable } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { type Syntax, Templates } from '#/ast/templates';

// --- [TYPES] ---------------------------------------------------------------------------

type Fragment = { readonly type: ESTree.Node['type']; readonly range: readonly [start: number, end: number]; readonly text: string };
type Pieces = Readonly<Record<string, ESTree.Node | Fragment>>;
type Edit = { readonly range: [number, number]; readonly text: string };
type Span = readonly [start: number, end: number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const RANKS = new Map([
    ['SequenceExpression', 0],
    ['ArrowFunctionExpression', 1],
    ['AssignmentExpression', 1],
    ['YieldExpression', 1],
    ['ConditionalExpression', 2],
    ['LogicalExpression', 3],
    ['BinaryExpression', 5],
    ['TSAsExpression', 5],
    ['TSSatisfiesExpression', 5],
    ['AwaitExpression', 6],
    ['TSTypeAssertion', 6],
    ['UnaryExpression', 6],
    ['UpdateExpression', 7],
]);
const SLOTS = new Map<string, Readonly<Record<string, number>>>([
    ['AwaitExpression', { argument: 6 }],
    ['BinaryExpression', { left: 6, right: 6 }],
    ['CallExpression', { callee: 8 }],
    ['ClassDeclaration', { superClass: 8 }],
    ['ClassExpression', { superClass: 8 }],
    ['ConditionalExpression', { test: 3 }],
    ['LogicalExpression', { left: 4, right: 4 }],
    ['MemberExpression', { object: 8 }],
    ['NewExpression', { callee: 8 }],
    ['TSAsExpression', { expression: 6 }],
    ['TSNonNullExpression', { expression: 8 }],
    ['TSSatisfiesExpression', { expression: 6 }],
    ['TaggedTemplateExpression', { tag: 8 }],
    ['UnaryExpression', { argument: 6 }],
]);
const INVERSE: Partial<Record<ESTree.BinaryOperator, string>> = { '==': '!=', '!=': '==', '===': '!==', '!==': '===' };
const isTyped = Nodes.is('TSTypeAnnotation', 'TSTypeParameterInstantiation');
const CONTINUATIONS = /^[([+\-/`<]/u;
const BLOCK_STARTS = /^(?:\{|(?:async )?function|class|let ?\[)/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const enclose = (text: string, child: Syntax, parent: Syntax | null, slot: string | undefined): string => {
    const isChained = parent?.type === 'LogicalExpression' && child.operator === parent.operator;
    const needed = parent === null ? 0 : (SLOTS.get(parent.type)?.[slot ?? ''] ?? 1);
    const opens = text.startsWith('{') && parent?.type === 'ArrowFunctionExpression' && slot === 'body';
    return (!isChained && (RANKS.get(child.type) ?? 8) < needed) || opens ? `(${text})` : text;
};

const place = (text: string, syntax: Syntax, site: ESTree.Node): string => {
    const { parent } = site;
    return enclose(text, syntax, parent, parent === null ? undefined : Templates.children(parent).find(([, child]) => child === site)?.[0]);
};

const opens = (sourceCode: SourceCode, node: ESTree.Node): boolean => Nodes.closest(node, Nodes.is('ExpressionStatement'))?.range[0] === node.range[0] && ![undefined, ';', '{', '}'].includes(sourceCode.getTokenBefore(node)?.value);

const stages = (sourceCode: SourceCode, node: ESTree.Node) => {
    const steps = node.parent === null ? [] : Pipes.steps(sourceCode, node.parent);
    const position = steps.indexOf(node);
    return { steps, position, pipe: position > 0 ? node.parent : null };
};

const fragment = (sourceCode: SourceCode, held: ESTree.Node | Fragment): Fragment => {
    const { pipe } = 'text' in held ? { pipe: null } : stages(sourceCode, held);
    const whole = 'text' in held ? held : { type: held.type, range: held.range, text: sourceCode.getText(held) };
    return pipe === null ? whole : { type: pipe.type, range: [pipe.range[0], held.range[1]], text: `${sourceCode.text.slice(pipe.range[0], held.range[1])})` };
};

const imported = (syntax: Syntax): readonly string[] => [...(Templates.member(syntax)?.slice(0, 1) ?? []), ...Templates.children(syntax).flatMap(([, child]) => imported(child))];

const within = ([start, end]: Span, [from, to]: Span): boolean => from <= start && end <= to;

// --- [COMPOSITION] ---------------------------------------------------------------------

const Edits = {
    imports: (sourceCode: SourceCode, site: ESTree.Node, { replaced, kept, modules }: { readonly replaced: Span; readonly kept: readonly Span[]; readonly modules: ReadonlySet<string> }) => {
        const scope = sourceCode.getScope(site);
        const rows = Members.imports(sourceCode).filter(({ typeOnly }) => !typeOnly);
        const held = new Map(
            rows.flatMap(({ module, name, variable }) => {
                const label = name ?? module;
                return Scopes.lookup(scope, variable.name) === variable && (module === '' || name === undefined) && label !== '' ? [[label, variable.name] as const] : [];
            }),
        );
        const root = rows.find(({ module, name, variable }) => module === '' && name === undefined && Scopes.lookup(scope, variable.name) === variable)?.variable.name;
        const names = new Map([...modules].map((module) => [module, held.get(module) ?? (root === undefined ? module : `${root}.${module}`)] as const));
        const missing = [...modules].filter((module) => !held.has(module) && root === undefined);
        const isFree = missing.every((module) => !Scopes.binds(scope, module) && sourceCode.scopeManager.globalScope?.through.every(({ identifier }) => identifier.name !== module) !== false);
        const unused = new Set(
            rows
                .filter(({ variable }) => {
                    const used = variable.references.map(({ identifier }) => identifier);
                    return used.length > 0 && ![...names.values()].includes(variable.name) && used.every(({ range }) => within(range, replaced) && !kept.some((span) => within(range, span)));
                })
                .map(({ specifier }) => specifier),
        );
        const listed = (declaration: ESTree.ImportDeclaration) => declaration.specifiers.filter((specifier) => specifier.type === 'ImportSpecifier');
        const declarations = [...new Set(rows.map(({ declaration }) => declaration))];
        const target = missing.length === 0 ? undefined : (declarations.find((declaration) => declaration.source.value === 'effect' && listed(declaration).length > 0) ?? declarations[0]);
        const edits = declarations.flatMap((declaration): readonly Edit[] => {
            const specifiers = listed(declaration);
            const isList = target === declaration && declaration.source.value === 'effect' && specifiers.length > 0;
            const remaining = specifiers.filter((specifier) => !unused.has(specifier));
            const added = isList ? missing : [];
            const [first] = specifiers;
            const last = specifiers.at(-1);
            const separate = target === declaration && !isList ? missing.map((module) => `import * as ${module} from 'effect/${module}';\n`).join('') : '';
            const isEmpty = remaining.length + added.length === 0 && declaration.specifiers.every((specifier) => unused.has(specifier));
            const end = declaration.range[1] + Number(sourceCode.text[declaration.range[1]] === '\n');
            const list = [...remaining.map((specifier) => sourceCode.getText(specifier)), ...added].toSorted((left, right) => Number(left > right) - Number(left < right)).join(', ');
            const isChanged = first !== undefined && last !== undefined && (added.length > 0 || remaining.length < specifiers.length);
            const removed: readonly Edit[] = isEmpty ? [{ range: [declaration.range[0], end], text: separate }] : [];
            const inserted: readonly Edit[] = isEmpty || separate === '' ? [] : [{ range: [declaration.range[0], declaration.range[0]], text: separate }];
            const listing: readonly Edit[] = !isEmpty && isChanged ? [{ range: [first.range[0], last.range[1]], text: list }] : [];
            return [...removed, ...listing, ...inserted];
        });
        return isFree && (missing.length === 0 || target !== undefined) ? { edits, names } : undefined;
    },
    to:
        (sourceCode: SourceCode, node: ESTree.Node, given: string, captures: Pieces, wrap = (text: string): string => text): FixFn =>
        () => {
            const { steps, position, pipe: chain } = stages(sourceCode, node);
            const call = Templates.call(given);
            const [subject, input] = call?.arguments ?? [];
            const value = subject === undefined ? undefined : captures[given.slice(subject.start, subject.end)];
            const start = value === undefined || 'text' in value ? 0 : steps.indexOf(value) + 1;
            const step = start > 0 && start <= position && steps.length - (position - start) > 2 ? steps[start] : undefined;
            const template = call === undefined || step === undefined ? given : `${given.slice(0, call.callee.end)}${input === undefined ? '' : `(${given.slice(input.start)}`}`;
            const syntax = Templates.parse(template);
            const pipe = step === undefined ? chain : null;
            const first = pipe === null ? undefined : steps[0];
            const next = pipe === null ? undefined : steps[position + 1];
            const isMethod = pipe?.type === 'CallExpression' && !pipe.arguments.some((argument) => argument === first);
            const site = pipe !== null && (next === undefined || isMethod) ? pipe : node;
            const range: [number, number] = next === undefined || first === undefined ? [(step ?? site).range[0], site.range[1]] : [first.range[0], isMethod ? next.range[0] : node.range[1]];
            const kept = Object.entries(captures).flatMap(([label, held]): readonly Span[] => (template.includes(label) ? [fragment(sourceCode, held).range] : []));
            const plan = Edits.imports(sourceCode, node, { replaced: range, kept, modules: new Set(imported(syntax)) });
            const captured = captures[template];
            const root = captured === undefined ? syntax : { ...captured, type: fragment(sourceCode, captured).type, start: 0, end: 0 };
            const scope = sourceCode.getScope(node);
            const text = Templates.render(template, (part, owner, slot) => {
                const held = captures[template.slice(part.start, part.end)];
                const piece = held === undefined ? undefined : fragment(sourceCode, held);
                const global = part.type === 'MemberExpression' ? Templates.global(part) : undefined;
                const [module] = part.type === 'MemberExpression' ? (Templates.member(part) ?? []) : [];
                const own = piece === undefined ? undefined : { start: part.start, end: part.end, text: enclose(piece.text, { ...held, type: piece.type, start: 0, end: 0 }, owner, slot) };
                const native = global === undefined || Scopes.binds(scope, global) ? undefined : { start: part.start, end: part.end, text: global };
                return own ?? native ?? (module === undefined ? undefined : { start: part.start, end: part.start + module.length, text: plan?.names.get(module) ?? module });
            });
            const placed = next === undefined ? place(text, root, site) : text;
            const continued = next !== undefined && isMethod ? `${enclose(text, root, { type: 'MemberExpression', start: 0, end: 0 }, 'object')}.pipe(` : placed;
            const isAmbiguous = (opens(sourceCode, site) && CONTINUATIONS.test(continued)) || (Nodes.closest(site, Nodes.is('ExpressionStatement'))?.range[0] === range[0] && BLOCK_STARTS.test(continued));
            const losesComment = sourceCode.getCommentsInside(node.parent ?? node).some((comment) => within(comment.range, range) && !kept.some((span) => within(comment.range, span)));
            const losesType = Nodes.all(sourceCode, site, { matches: isTyped, enters: (child) => !kept.some((span) => within(child.range, span)) }).some(({ range: held }) => within(held, range));
            return plan === undefined || isAmbiguous || losesComment || losesType ? null : [...plan.edits, { range, text: wrap(continued) }];
        },
    rewrite: (sourceCode: SourceCode, node: ESTree.Node | undefined, rows: Readonly<Record<string, string>>): FixFn | undefined =>
        node === undefined
            ? undefined
            : Object.entries(rows)
                  .values()
                  .flatMap(([from, to]) => {
                      const captures = Templates.match(sourceCode, from, node);
                      return captures === undefined ? [] : [Edits.to(sourceCode, node, to, captures)];
                  })
                  .take(1)
                  .toArray()[0],
    apply: (sourceCode: SourceCode, node: ESTree.Node, edits: readonly Edit[]): Fragment => ({
        type: edits.some(({ range: [start, end] }) => start === node.range[0] && end === node.range[1]) ? 'Identifier' : node.type,
        range: node.range,
        text: edits.toSorted((left, right) => right.range[0] - left.range[0]).reduce((held, { range: [start, end], text }) => held.slice(0, start - node.range[0]) + text + held.slice(end - node.range[0]), sourceCode.getText(node)),
    }),
    negate: (sourceCode: SourceCode, node: ESTree.Node, { operator, truth, keeps = false }: { readonly operator?: ESTree.LogicalOperator; readonly truth: boolean; readonly keeps?: boolean }): readonly Edit[] => {
        const before = sourceCode.getTokenBefore(node);
        const after = sourceCode.getTokenAfter(node);
        const isGrouped = before?.value === '(' && after?.value === ')';
        const isLoose = !isGrouped && (RANKS.get(node.type) ?? 8) < 6;
        const chain = node.type === 'LogicalExpression' && node.operator === operator ? node : undefined;
        const swapped = chain === undefined && node.type === 'BinaryExpression' ? INVERSE[node.operator] : undefined;
        const join = node.type === 'BinaryExpression' || node.type === 'LogicalExpression' ? sourceCode.getFirstTokenBetween(node.left, node.right, ({ value }) => value === node.operator) : null;
        const replacement = swapped ?? (chain?.operator === '&&' ? '||' : '&&');
        const isBare = isGrouped && sourceCode.getCommentsBefore(node).length + sourceCode.getCommentsAfter(node).length === 0;
        const stripped = node.type === 'UnaryExpression' && node.operator === '!' && (truth || (node.argument.type === 'UnaryExpression' && node.argument.operator === '!'));
        const literal: readonly Edit[] = node.type === 'Literal' && typeof node.value === 'boolean' ? [{ range: node.range, text: String(!node.value) }] : [];
        const isTight = isBare && (RANKS.get(node.type) ?? 8) >= 6;
        const opening: readonly Edit[] = isGrouped ? [{ range: isTight ? [...before.range] : [before.range[0], before.range[0]], text: '!' }] : [{ range: [node.range[0], node.range[0]], text: isLoose ? '!(' : '!' }];
        const loosened: readonly Edit[] = isLoose ? [{ range: [node.range[1], node.range[1]], text: ')' }] : [];
        const closing: readonly Edit[] = isGrouped && isTight ? [{ range: [...after.range], text: '' }] : loosened;
        const removed: readonly Edit[] = stripped ? [{ range: [node.range[0], node.range[0] + 1], text: '' }] : literal;
        return join !== null && (chain !== undefined || swapped !== undefined)
            ? [
                  { range: join.range, text: replacement },
                  ...(chain !== undefined && isBare && !keeps ? [before, after].map(({ range }): Edit => ({ range: [...range], text: '' })) : []),
                  ...(chain === undefined ? [] : [chain.left, chain.right].flatMap((side) => Edits.negate(sourceCode, side, { operator: chain.operator, truth }))),
              ]
            : [...removed, ...(removed.length === 0 ? [...opening, ...closing] : [])];
    },
    encloses: (node: ESTree.Node, operator: ESTree.LogicalOperator): boolean => place('', { type: 'LogicalExpression', start: 0, end: 0, operator }, node) !== '',
    opens,
    remove: ({ text }: SourceCode, { range: [start, end] }: ESTree.Node): Edit => ({ range: [start, end + Number(text[end] === '\n')], text: '' }),
    rename: (variable: Variable, text: string): readonly Edit[] =>
        [...new Set(Scopes.reads(variable))].map((read): Edit => {
            const property = read.parent?.type === 'Property' && read.parent.shorthand ? read.parent : undefined;
            const exported = read.parent?.type === 'ExportSpecifier' && read.parent.local.range[0] === read.parent.exported.range[0] ? `${text} as ${variable.name}` : text;
            return { range: [...read.range], text: property === undefined ? exported : `${variable.name}: ${text}` };
        }),
    inline:
        (sourceCode: SourceCode, declarator: ESTree.VariableDeclarator, use: ESTree.Node): FixFn =>
        (fixer) => {
            const { init, parent } = declarator;
            const isOnly = parent.type === 'VariableDeclaration' && parent.declarations.length === 1;
            const declaration = isOnly ? parent : declarator;
            const after = sourceCode.getTokenAfter(declaration);
            const before = sourceCode.getTokenBefore(declaration);
            const line = sourceCode.text[parent.range[1]] === '\n' && (before === null || sourceCode.text.slice(before.range[1], parent.range[0]).includes('\n')) ? 1 : 0;
            const removed = isOnly ? fixer.removeRange([parent.range[0], parent.range[1] + line]) : fixer.removeRange(after?.value === ',' ? [declarator.range[0], after.range[1]] : [before?.range[0] ?? declarator.range[0], declarator.range[1]]);
            const assign = sourceCode.getTokenAfter(declarator.id);
            const property = use.parent?.type === 'Property' && use.parent.value === use ? use.parent : undefined;
            const joinsStatements = isOnly && after !== null && (after.type === 'String' || (before !== null && before.value !== ';' && (after.type === 'Template' || after.type === 'RegularExpression' || CONTINUATIONS.test(after.value))));
            const startsDirective = init?.type === 'Literal' && typeof init.value === 'string' && use.parent?.type === 'ExpressionStatement';
            const startsTemplate = init?.type === 'TemplateLiteral' && Nodes.closest(use, Nodes.is('ExpressionStatement'))?.range[0] === use.range[0];
            const changesClassName = init?.type === 'ClassExpression' && init.id === null && property !== undefined && declarator.id.type === 'Identifier' && Nodes.key(property) !== declarator.id.name;
            const losesComment = init !== null && sourceCode.getCommentsInside(parent).some(({ range: [start, end] }) => start >= removed.range[0] && end <= removed.range[1] && (start < init.range[0] || end > init.range[1]));
            const value = assign?.value === '=' ? sourceCode.text.slice(assign.range[1], declarator.range[1]).trim() : '';
            const key = Nodes.key(property) === '__proto__' ? "['__proto__']" : sourceCode.getText(use);
            const replacement = property?.shorthand === true ? `${key}: ${value}` : value;
            return value.length === 0 || joinsStatements || startsDirective || startsTemplate || changesClassName || losesComment ? null : [removed, fixer.replaceText(use, replacement)];
        },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Edit, Edits, type Fragment, type Pieces };
