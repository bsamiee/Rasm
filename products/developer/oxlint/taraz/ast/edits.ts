import type { ESTree, FixFn, Variable } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import type { Program } from '#/ast/program';
import { type Syntax, Templates } from '#/ast/templates';

// --- [VALUES] --------------------------------------------------------------------------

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
const CONTINUATIONS = /^[\(+\-\/<\[`]/v;
const BLOCK_STARTS = /^(?:\{|(?:async )?function|class|let ?\[)/v;

// --- [TYPES] ---------------------------------------------------------------------------

type Fragment = { readonly type: ESTree.Node['type']; readonly range: readonly [start: number, end: number]; readonly text: string };
type Pieces = Readonly<Record<string, ESTree.Node | Fragment>>;
type Edit = { readonly range: [number, number]; readonly text: string };
type Span = readonly [start: number, end: number];

// --- [OPERATIONS] ----------------------------------------------------------------------

const isTyped = Nodes.is('TSTypeAnnotation', 'TSTypeParameterInstantiation');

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

const stages = (program: Program, node: ESTree.Node) => {
    const steps = node.parent === null ? [] : program.steps(node.parent);
    const position = steps.indexOf(node);
    return { steps, position, pipe: position > 0 ? node.parent : null };
};

const fragment = (program: Program, held: ESTree.Node | Fragment): Fragment => {
    const { pipe } = 'text' in held ? { pipe: null } : stages(program, held);
    const whole = 'text' in held ? held : { type: held.type, range: held.range, text: program.text(held) };
    return pipe === null ? whole : { type: pipe.type, range: [pipe.range[0], held.range[1]], text: `${program.source.text.slice(pipe.range[0], held.range[1])})` };
};

const imported = (syntax: Syntax): readonly string[] => [...(Templates.member(syntax)?.slice(0, 1) ?? []), ...Templates.children(syntax).flatMap(([, child]) => imported(child))];

const within = ([start, end]: Span, [from, to]: Span): boolean => from <= start && end <= to;

const importing = (program: Program, site: ESTree.Node, { replaced, kept, modules }: { readonly replaced: Span; readonly kept: readonly Span[]; readonly modules: ReadonlySet<string> }) => {
    const rows = program.imports.filter(({ typeOnly }) => !typeOnly);
    const seen = rows.filter(({ variable }) => program.lookup(site, variable.name) === variable);
    const held = new Map(seen.flatMap(({ module, name, variable }) => (module === '' || name === undefined ? [[name ?? module, variable.name] as const] : [])));
    const root = held.get('');
    const names = new Map([...modules].map((module) => [module, held.get(module) ?? (root === undefined ? module : `${root}.${module}`)] as const));
    const missing = root === undefined ? [...modules].filter((module) => !held.has(module)) : [];
    const isFree = missing.every((module) => !program.binds(site, module) && program.globals(new Set([module])).length === 0);
    const unused = new Set(rows.filter(({ variable: { name, references } }) => references.length > 0 && !names.values().toArray().includes(name) && references.every(({ identifier: { range } }) => within(range, replaced) && !kept.some((span) => within(range, span)))).map(({ specifier }) => specifier));
    const listed = (declaration: ESTree.ImportDeclaration) => declaration.specifiers.filter((specifier) => specifier.type === 'ImportSpecifier');
    const declarations = [...new Set(rows.map(({ declaration }) => declaration))];
    const roots = declarations.filter((declaration) => declaration.source.value === 'effect' && listed(declaration).length > 0);
    const target = missing.length === 0 ? undefined : (roots[0] ?? declarations[0]);
    const edits = declarations.flatMap((declaration): readonly Edit[] => {
        const specifiers = listed(declaration);
        const [first] = specifiers;
        const last = specifiers.at(-1);
        const [start, end] = declaration.range;
        const isList = target === declaration && roots.includes(declaration);
        const texts = [...specifiers.filter((specifier) => !unused.has(specifier)).map((specifier) => program.text(specifier)), ...(isList ? missing : [])];
        const separate = target === declaration && !isList ? missing.map((module) => `import * as ${module} from 'effect/${module}';\n`).join('') : '';
        const isEmpty = texts.length === 0 && declaration.specifiers.every((specifier) => unused.has(specifier));
        const isListed = !isEmpty && first !== undefined && last !== undefined && (isList || texts.length < specifiers.length);
        return [
            ...(isListed ? [{ range: [first.range[0], last.range[1]], text: texts.toSorted((left, right) => Number(left > right) - Number(left < right)).join(', ') } satisfies Edit] : []),
            ...(isEmpty || separate !== '' ? [{ range: [start, isEmpty ? end + Number(program.source.text[end] === '\n') : start], text: separate } satisfies Edit] : []),
        ];
    });
    return isFree && (missing.length === 0 || target !== undefined) ? { edits, names } : undefined;
};

const Edits = {
    to:
        (program: Program, node: ESTree.Node, given: string, captures: Pieces, wrap = (text: string): string => text): FixFn =>
        () => {
            const { steps, position, pipe: chain } = stages(program, node);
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
            const kept = Object.entries(captures).flatMap(([label, held]): readonly Span[] => (template.includes(label) ? [fragment(program, held).range] : []));
            const plan = importing(program, node, { replaced: range, kept, modules: new Set(imported(syntax)) });
            const captured = captures[template];
            const root = captured === undefined ? syntax : { ...captured, type: fragment(program, captured).type, start: 0, end: 0 };
            const text = Templates.render(template, (part, owner, slot) => {
                const held = captures[template.slice(part.start, part.end)];
                const piece = held === undefined ? undefined : fragment(program, held);
                const global = part.type === 'MemberExpression' ? Templates.global(part) : undefined;
                const [module] = part.type === 'MemberExpression' ? (Templates.member(part) ?? []) : [];
                const own = piece === undefined ? undefined : { start: part.start, end: part.end, text: enclose(piece.text, { ...held, type: piece.type, start: 0, end: 0 }, owner, slot) };
                const native = global === undefined || program.binds(node, global) ? undefined : { start: part.start, end: part.end, text: global };
                return own ?? native ?? (module === undefined ? undefined : { start: part.start, end: part.start + module.length, text: plan?.names.get(module) ?? module });
            });
            const placed = next === undefined ? place(text, root, site) : text;
            const continued = next !== undefined && isMethod ? `${enclose(text, root, { type: 'MemberExpression', start: 0, end: 0 }, 'object')}.pipe(` : placed;
            const opened = Nodes.closest(site, Nodes.is('ExpressionStatement'))?.range[0];
            const continues = opened === site.range[0] && ![undefined, ';', '{', '}'].includes(program.source.getTokenBefore(site)?.value) && CONTINUATIONS.test(continued);
            const isAmbiguous = continues || (opened === range[0] && BLOCK_STARTS.test(continued));
            const losesComment = program.source.getCommentsInside(node.parent ?? node).some((comment) => within(comment.range, range) && !kept.some((span) => within(comment.range, span)));
            const losesType = program.all(site, isTyped, (child) => !kept.some((span) => within(child.range, span))).some(({ range: held }) => within(held, range));
            return plan === undefined || isAmbiguous || losesComment || losesType ? null : [...plan.edits, { range, text: wrap(continued) }];
        },
    rewrite: (program: Program, node: ESTree.Node | undefined, rows: Readonly<Record<string, string>>): FixFn | undefined =>
        node === undefined
            ? undefined
            : Object.entries(rows)
                  .values()
                  .flatMap(([from, to]) => {
                      const captures = Templates.match(program, from, node);
                      return captures === undefined ? [] : [Edits.to(program, node, to, captures)];
                  })
                  .take(1)
                  .toArray()[0],
    apply: (program: Program, node: ESTree.Node, edits: readonly Edit[]): Fragment => ({
        type: edits.some(({ range: [start, end] }) => start === node.range[0] && end === node.range[1]) ? 'Identifier' : node.type,
        range: node.range,
        text: edits.toSorted((left, right) => right.range[0] - left.range[0]).reduce((held, { range: [start, end], text }) => held.slice(0, start - node.range[0]) + text + held.slice(end - node.range[0]), program.text(node)),
    }),
    remove: (program: Program, { range: [start, end] }: ESTree.Node): Edit => ({ range: [start, end + Number(program.source.text[end] === '\n')], text: '' }),
    rename: (program: Program, variable: Variable, text: string): readonly Edit[] =>
        [...new Set(program.reads(variable))].map((read): Edit => {
            const property = Nodes.as(read.parent, 'Property');
            const exported = read.parent?.type === 'ExportSpecifier' && read.parent.local.range[0] === read.parent.exported.range[0] ? `${text} as ${variable.name}` : text;
            return { range: [...read.range], text: property?.shorthand === true ? `${variable.name}: ${text}` : exported };
        }),
    inline:
        (program: Program, declarator: ESTree.VariableDeclarator, use: ESTree.Node): FixFn =>
        (fixer) => {
            const { init, parent } = declarator;
            const isOnly = parent.type === 'VariableDeclaration' && parent.declarations.length === 1;
            const declaration = isOnly ? parent : declarator;
            const after = program.source.getTokenAfter(declaration);
            const before = program.source.getTokenBefore(declaration);
            const line = program.source.text[parent.range[1]] === '\n' && (before === null || program.source.text.slice(before.range[1], parent.range[0]).includes('\n')) ? 1 : 0;
            const removed = isOnly ? fixer.removeRange([parent.range[0], parent.range[1] + line]) : fixer.removeRange(after?.value === ',' ? [declarator.range[0], after.range[1]] : [before?.range[0] ?? declarator.range[0], declarator.range[1]]);
            const assign = program.source.getTokenAfter(declarator.id);
            const property = Nodes.owner(use, 'Property', 'value');
            const joinsStatements = isOnly && after !== null && (after.type === 'String' || (before !== null && before.value !== ';' && (after.type === 'Template' || after.type === 'RegularExpression' || CONTINUATIONS.test(after.value))));
            const startsDirective = init?.type === 'Literal' && typeof init.value === 'string' && use.parent?.type === 'ExpressionStatement';
            const startsTemplate = init?.type === 'TemplateLiteral' && Nodes.closest(use, Nodes.is('ExpressionStatement'))?.range[0] === use.range[0];
            const changesClassName = init?.type === 'ClassExpression' && init.id === null && property !== undefined && declarator.id.type === 'Identifier' && Nodes.key(property) !== declarator.id.name;
            const losesComment = init !== null && program.source.getCommentsInside(parent).some(({ range: [start, end] }) => start >= removed.range[0] && end <= removed.range[1] && (start < init.range[0] || end > init.range[1]));
            const value = assign?.value === '=' ? program.source.text.slice(assign.range[1], declarator.range[1]).trim() : '';
            const key = Nodes.key(property) === '__proto__' ? "['__proto__']" : program.text(use);
            const replacement = property?.shorthand === true ? `${key}: ${value}` : value;
            return value.length === 0 || joinsStatements || startsDirective || startsTemplate || changesClassName || losesComment ? null : [removed, fixer.replaceText(use, replacement)];
        },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Edit, Edits, type Pieces };
