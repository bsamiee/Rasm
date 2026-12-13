import { posix } from 'node:path';
import type { Context, CreateOnceRule, Diagnostic, ESTree, FixFn, RuleMeta, SourceCode, Suggestion } from '@oxlint/plugins';
import { Nodes } from '#/ast/nodes';
import manifest from '#/package.json' with { type: 'json' };

// --- [TYPES] ---------------------------------------------------------------------------

type Finding<M extends string> = Pick<Diagnostic, 'data' | 'fix'> & {
    readonly node: ESTree.Node;
    readonly messageId: M;
    readonly suggest?: (Suggestion & { readonly messageId: M })[];
};
type Findings<M extends string> = readonly (Finding<M> | Findings<M>)[];
type Handler<N, M extends string> = { check(node: N, context: Context): Findings<M> }['check'];

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONTINUATIONS = new Set(['(', '[', '+', '-', '/']);
const ROOT = new URL('.', import.meta.url).pathname;
const PAGES = new URL(`blob/${manifest.name}@${manifest.version}/${manifest.repository.directory}/`, manifest.repository.url.replace(/^git\+(?<origin>.+)\.git$/u, '$<origin>/'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const reportFindings = (findings: Findings<string>, report: Context['report']): void => (findings.length === 0 ? undefined : findings.forEach((finding) => ('node' in finding ? report(finding) : reportFindings(finding, report))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Rule = {
    make: <const M extends Readonly<Record<string, string>>>(
        url: string,
        {
            check,
            description,
            ...meta
        }: Required<Pick<RuleMeta, 'type'>> &
            Pick<RuleMeta, 'defaultOptions' | 'fixable' | 'hasSuggestions' | 'schema'> & {
                readonly description: string;
                readonly messages: M;
                readonly check: { readonly [K in ESTree.Node['type'] as K | `${K}:exit`]?: Handler<ESTree.Node & { readonly type: K }, keyof M & string> } & Readonly<Record<string, Handler<ESTree.Node, keyof M & string> | undefined>>;
            },
    ): readonly [string, CreateOnceRule] => {
        const { dir, name } = posix.parse(posix.relative(ROOT, new URL(url).pathname));
        return [
            name,
            {
                meta: { ...meta, docs: { description, url: new URL(`${dir}/${name}.md`, PAGES).href } },
                createOnce: (context) =>
                    Object.fromEntries(
                        Object.entries<Handler<ESTree.Node, keyof M & string> | undefined>(check).flatMap(([selector, handler]) =>
                            handler === undefined ? [] : [[selector, (node: ESTree.Node) => reportFindings(handler(node, context), context.report)] as const],
                        ),
                    ),
            },
        ];
    },
    inline:
        (sourceCode: SourceCode, declarator: ESTree.VariableDeclarator, use: ESTree.Node): FixFn =>
        (fixer) => {
            const { init, parent } = declarator;
            const isOnly = parent.type === 'VariableDeclaration' && parent.declarations.length === 1;
            const declaration = isOnly ? parent : declarator;
            const after = sourceCode.getTokenAfter(declaration);
            const before = sourceCode.getTokenBefore(declaration);
            const removed = isOnly ? fixer.remove(parent) : fixer.removeRange(after?.value === ',' ? [declarator.range[0], after.range[1]] : [before?.range[0] ?? declarator.range[0], declarator.range[1]]);
            const assign = sourceCode.getTokenAfter(declarator.id);
            const property = use.parent?.type === 'Property' && use.parent.value === use ? use.parent : undefined;
            const joinsStatements = isOnly && after !== null && (after.type === 'String' || (before !== null && before.value !== ';' && (after.type === 'Template' || after.type === 'RegularExpression' || CONTINUATIONS.has(after.value))));
            const startsDirective = init?.type === 'Literal' && typeof init.value === 'string' && use.parent?.type === 'ExpressionStatement';
            const startsTemplate = init?.type === 'TemplateLiteral' && Nodes.closest(use, Nodes.is('ExpressionStatement'))?.range[0] === use.range[0];
            const changesClassName = init?.type === 'ClassExpression' && init.id === null && property !== undefined && declarator.id.type === 'Identifier' && Nodes.key(property) !== declarator.id.name;
            const losesComment = init !== null && sourceCode.getCommentsInside(parent).some(({ range: [start, end] }) => start >= removed.range[0] && end <= removed.range[1] && (start < init.range[0] || end > init.range[1]));
            const value = assign?.value === '=' ? sourceCode.text.slice(assign.range[1], declarator.range[1]).trim() : '';
            return value.length === 0 || joinsStatements || startsDirective || startsTemplate || changesClassName || losesComment
                ? null
                : [removed, property?.shorthand === true ? fixer.insertTextAfter(use, `: ${value}`) : fixer.replaceText(use, value)];
        },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rule };
