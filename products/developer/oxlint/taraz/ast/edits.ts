import type { ESTree, FixFn, SourceCode, Variable } from '@oxlint/plugins';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { type Captures, type Syntax, Templates } from '#/ast/templates';

// --- [TYPES] ---------------------------------------------------------------------------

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
const SLOTS = new Map([
    ['AwaitExpression.argument', 6],
    ['BinaryExpression.left', 6],
    ['BinaryExpression.right', 6],
    ['CallExpression.callee', 8],
    ['ClassDeclaration.superClass', 8],
    ['ClassExpression.superClass', 8],
    ['ConditionalExpression.test', 3],
    ['LogicalExpression.left', 4],
    ['LogicalExpression.right', 4],
    ['MemberExpression.object', 8],
    ['NewExpression.callee', 8],
    ['TSAsExpression.expression', 6],
    ['TSNonNullExpression.expression', 8],
    ['TSSatisfiesExpression.expression', 6],
    ['TaggedTemplateExpression.tag', 8],
    ['UnaryExpression.argument', 6],
]);
const CONTINUATIONS = /^[([+\-/`<]/u;
const BLOCK_STARTS = /^(?:\{|(?:async )?function|class|let ?\[)/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const enclose = (text: string, child: Syntax, parent: Syntax | null, slot: string | undefined): string => {
    const operator = 'operator' in child && parent !== null && 'operator' in parent && parent.type === 'LogicalExpression' && child.operator === parent.operator;
    const needed = parent === null ? 0 : (SLOTS.get(`${parent.type}.${slot ?? ''}`) ?? 1);
    const opens = text.startsWith('{') && parent?.type === 'ArrowFunctionExpression' && slot === 'body';
    return (!operator && (RANKS.get(child.type) ?? 8) < needed) || opens ? `(${text})` : text;
};

const slotOf = (parent: Syntax | null, child: ESTree.Node): string | undefined => (parent === null ? undefined : Templates.children(parent).find(([, held]) => held === child)?.[0]);

const stages = (sourceCode: SourceCode, node: ESTree.Node) => {
    const steps = node.parent === null ? [] : Pipes.steps(sourceCode, node.parent);
    const position = steps.indexOf(node);
    return { first: position > 0 ? steps[0] : undefined, next: position > 0 ? steps[position + 1] : undefined, pipe: position > 0 ? node.parent : null };
};

const within = ([start, end]: Span, [from, to]: Span): boolean => from <= start && end <= to;

const imports = (sourceCode: SourceCode, site: ESTree.Node, replaced: Span, kept: readonly Span[], modules: ReadonlySet<string>) => {
    const scope = sourceCode.getScope(site);
    const rows = Members.imports(sourceCode);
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
        const isList = target === declaration && specifiers.length > 0;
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
        const listing: readonly Edit[] = !isEmpty && isChanged ? [{ range: [first.range[0], last.range[1]], text: list }] : [];
        return [...removed, ...listing, ...(isEmpty || separate === '' ? [] : [{ range: [declaration.range[0], declaration.range[0]] as [number, number], text: separate }])];
    });
    return isFree && (missing.length === 0 || target !== undefined) ? { edits, names } : undefined;
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Edits = {
    render: (sourceCode: SourceCode, template: string, captures: Captures, names: ReadonlyMap<string, string>): string => {
        const pieces = (node: Syntax, parent: Syntax | null, slot?: string): readonly { readonly start: number; readonly end: number; readonly text: string }[] => {
            const label = node.type === 'Identifier' && 'name' in node ? String(node.name) : undefined;
            const captured = label === undefined ? undefined : captures[label];
            const module = Templates.member(node) === undefined || node.type !== 'MemberExpression' ? undefined : Templates.member(node)?.[0];
            const { pipe } = captured === undefined ? { pipe: null } : stages(sourceCode, captured);
            const text = captured === undefined || pipe === null ? undefined : `${sourceCode.text.slice(pipe.range[0], captured.range[1])})`;
            const own = captured === undefined ? [] : [{ start: node.start, end: node.end, text: enclose(text ?? sourceCode.getText(captured), pipe ?? captured, parent, slot) }];
            return [...own, ...(module === undefined ? Templates.children(node).flatMap(([key, child]) => pieces(child, node, key)) : [{ start: node.start, end: node.start + module.length, text: names.get(module) ?? module }])];
        };
        return pieces(Templates.parse(template), null).reduceRight((text, piece) => text.slice(0, piece.start) + piece.text + text.slice(piece.end), template);
    },
    to:
        (sourceCode: SourceCode, node: ESTree.Node, template: string, captures: Captures): FixFn =>
        () => {
            const syntax = Templates.parse(template);
            const { first, next, pipe } = stages(sourceCode, node);
            const isMethod = pipe?.type === 'CallExpression' && !pipe.arguments.some((argument) => argument === first);
            const site = pipe !== null && (next === undefined || isMethod) ? pipe : node;
            const range: [number, number] = next === undefined || first === undefined ? [...site.range] : [first.range[0], isMethod ? next.range[0] : node.range[1]];
            const modules = (pattern: Syntax): readonly string[] => [...(Templates.member(pattern)?.slice(0, 1) ?? []), ...Templates.children(pattern).flatMap(([, child]) => modules(child))];
            const kept = Object.entries(captures).flatMap(([label, held]): readonly Span[] => (template.includes(label) ? [[stages(sourceCode, held).pipe?.range[0] ?? held.range[0], held.range[1]]] : []));
            const plan = imports(sourceCode, node, range, kept, new Set(modules(syntax)));
            const captured = captures[template];
            const root = captured ?? syntax;
            const text = plan === undefined ? '' : Edits.render(sourceCode, template, captures, plan.names);
            const parent = next === undefined ? site.parent : null;
            const placed = next === undefined ? enclose(text, root, parent, slotOf(parent, site)) : text;
            const continued = next !== undefined && isMethod ? `${enclose(text, root, { type: 'MemberExpression', start: 0, end: 0 }, 'object')}.pipe(` : placed;
            const before = sourceCode.getTokenBefore(site);
            const starts = Nodes.closest(site, Nodes.is('ExpressionStatement'))?.range[0] === range[0];
            const isAmbiguous = starts && ((before !== null && ![';', '{', '}'].includes(before.value) && CONTINUATIONS.test(continued)) || BLOCK_STARTS.test(continued));
            const losesComment = sourceCode.getCommentsInside(site).some((comment) => within(comment.range, range) && !kept.some((span) => within(comment.range, span)));
            return plan === undefined || isAmbiguous || losesComment ? null : [...plan.edits, { range, text: continued }];
        },
    rename: (sourceCode: SourceCode, variable: Variable, text: string): readonly Edit[] =>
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

export { type Edit, Edits };
