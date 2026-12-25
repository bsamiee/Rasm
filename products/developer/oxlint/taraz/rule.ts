import { posix } from 'node:path';
import type { Context, CreateOnceRule, DiagnosticData, ESTree, FixFn, RuleMeta, SourceCode } from '@oxlint/plugins';
import { Edits, type Pieces } from '#/ast/edits';
import { Members, type Selector } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { type Captures, Templates } from '#/ast/templates';
import { manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const ROOT = new URL('.', import.meta.url).pathname;

// --- [TYPES] ---------------------------------------------------------------------------

type Finding<M extends string> = { readonly node: ESTree.Node; readonly messageId: M; readonly data?: DiagnosticData; readonly captures?: Pieces; readonly to?: string | FixFn | undefined };
type Handler<N, M extends string> = { check(node: N, context: Context): readonly (Finding<M> | readonly Finding<M>[])[] }['check'];
type Definition<M extends string> = Pick<RuleMeta, 'defaultOptions' | 'schema'> &
    Required<Pick<RuleMeta, 'type'>> & {
        readonly description: string;
        readonly messages: Readonly<Record<M, string | { readonly fix: string } | { readonly suggest: string }>>;
        readonly templates?: readonly { readonly messageId: NoInfer<M>; readonly from: string; readonly to?: string; readonly when?: (captures: Captures, sourceCode: SourceCode, node: ESTree.Node) => boolean }[];
        readonly directives?: readonly string[];
        readonly uses?: Selector;
        readonly member?: Handler<ESTree.Node, NoInfer<M>>;
        readonly check?: { readonly [K in ESTree.Node['type']]?: Handler<ESTree.Node & { readonly type: K }, NoInfer<M>> } & Readonly<Record<string, Handler<ESTree.Node, NoInfer<M>> | undefined>>;
    };

// --- [OPERATIONS] ----------------------------------------------------------------------

const Rule = {
    family: <const M extends Readonly<Record<string, string>>>(url: string, rules: { readonly [K in keyof M]: Definition<M[K]> }): Readonly<Record<string, CreateOnceRule>> =>
        Object.fromEntries(
            Object.entries<Definition<string>>(rules).map(([id, { type, description, messages, directives, schema, defaultOptions, check = {}, member, templates = [], uses = {} }]) => {
                const rows = Map.groupBy(templates, ({ from }) => Templates.root(from));
                const held = Object.values(messages).filter((message) => typeof message === 'object');
                const docs = { description, url: manifest.page(posix.join(posix.dirname(posix.relative(ROOT, new URL(url).pathname)), id)) };
                return [
                    id,
                    {
                        meta: {
                            type,
                            docs,
                            messages: Object.fromEntries(Object.entries(messages).map(([key, message]) => [key, typeof message === 'string' ? message : Object.values(message).join('')])),
                            hasSuggestions: held.some((message) => 'suggest' in message),
                            ...(held.some((message) => 'fix' in message) && { fixable: 'code' }),
                            ...(schema !== undefined && { schema }),
                            ...(defaultOptions !== undefined && { defaultOptions }),
                            ...(directives !== undefined && { schema: [{ type: 'object', properties: { directives: { type: 'array', items: { type: 'string' } } }, additionalProperties: false }], defaultOptions: [{ directives: [...directives] }] }),
                        },
                        createOnce: (context) => {
                            const isTranslated = (site: ESTree.Node): boolean => {
                                const [option] = context.options;
                                const opening = typeof option === 'object' && option !== null && !Array.isArray(option) ? option['directives'] : undefined;
                                return Array.isArray(opening) && Nodes.isUnder(site, opening);
                            };
                            const run =
                                <N extends ESTree.Node>(handler: Handler<N, string>) =>
                                (node: N): void =>
                                    handler(node, context)
                                        .flatMap((group) => ('node' in group ? [group] : group))
                                        .filter(({ node: site }) => !isTranslated(site))
                                        .forEach(({ node: site, messageId, data, captures = {}, to }) => {
                                            const { sourceCode } = context;
                                            const message = messages[messageId];
                                            const edit = typeof to === 'string' ? Edits.to(sourceCode, site, to, captures) : to;
                                            const values = { ...Object.fromEntries(Object.entries(captures).map(([label, piece]) => [label.slice(1), 'text' in piece ? piece.text : sourceCode.getText(piece)])), ...data };
                                            const fix = edit !== undefined && typeof message === 'object' && 'fix' in message ? { fix: edit } : {};
                                            const suggest = edit !== undefined && typeof message === 'object' && 'suggest' in message ? { suggest: [{ messageId, data: values, fix: edit }] } : {};
                                            context.report({ node: site, messageId, data: values, ...fix, ...suggest });
                                        });
                            const rewrite = (root: string) =>
                                run((node) =>
                                    (rows.get(root) ?? [])
                                        .values()
                                        .flatMap(({ from, when, ...row }) => {
                                            const captures = Templates.match(context.sourceCode, from, node);
                                            return captures === undefined || when?.(captures, context.sourceCode, node) === false ? [] : [{ node, captures, ...row }];
                                        })
                                        .take(1)
                                        .toArray(),
                                );
                            const visits = [
                                ...Object.entries<Handler<ESTree.Node, string> | undefined>(check).flatMap(([key, handler]) => (handler === undefined ? [] : [[key, run(handler)] as const])),
                                ...(member === undefined ? [] : [['Program', () => Members.uses(context.sourceCode, uses).forEach(run(member))] as const]),
                                ...rows.keys().map((root) => {
                                    const [module = '', name] = root.split('.');
                                    return name === undefined ? ([root, rewrite(root)] as const) : (['Program', () => Pipes.calls(context.sourceCode, { [module]: [name] }).forEach(rewrite(root))] as const);
                                }),
                            ];
                            return Object.fromEntries(
                                Map.groupBy(visits, ([key]) => key)
                                    .entries()
                                    .map(([key, group]) => [key, (node: ESTree.Node): void => group.forEach(([, visit]) => visit(node))]),
                            );
                        },
                    },
                ];
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rule };
