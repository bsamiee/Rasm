import { posix } from 'node:path';
import type { Context, CreateOnceRule, DiagnosticData, ESTree, FixFn, RuleMeta, SourceCode } from '@oxlint/plugins';
import { Edits, type Pieces } from '#/ast/edits';
import { Members, type Selector } from '#/ast/members';
import { Pipes } from '#/ast/pipes';
import { type Captures, Templates } from '#/ast/templates';
import { manifest } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

type Finding<M extends string> = { readonly node: ESTree.Node; readonly messageId: M; readonly data?: DiagnosticData; readonly captures?: Pieces; readonly to?: string | FixFn | undefined };
type Handler<N, M extends string> = { check(node: N, context: Context): readonly (Finding<M> | readonly Finding<M>[])[] }['check'];
type Message = string | { readonly fix: string } | { readonly suggest: string };
type Definition<M extends string> = Pick<RuleMeta, 'defaultOptions' | 'schema'> &
    Required<Pick<RuleMeta, 'type'>> & {
        readonly description: string;
        readonly messages: Readonly<Record<M, Message>>;
        readonly templates?: readonly { readonly messageId: NoInfer<M>; readonly from: string; readonly to?: string; readonly when?: (captures: Captures, sourceCode: SourceCode) => boolean }[];
        readonly uses?: Selector;
        readonly member?: Handler<ESTree.Node, NoInfer<M>>;
        readonly check?: { readonly [K in ESTree.Node['type']]?: Handler<ESTree.Node & { readonly type: K }, NoInfer<M>> } & Readonly<Record<string, Handler<ESTree.Node, NoInfer<M>> | undefined>>;
    };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOT = new URL('.', import.meta.url).pathname;

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (message: Message): string => (typeof message === 'string' ? message : 'fix' in message ? message.fix : message.suggest);

const report = (context: Context, messages: Readonly<Record<string, Message>>, { node, messageId, data, captures = {}, to }: Finding<string>): void => {
    const { sourceCode } = context;
    const message = messages[messageId];
    const edit = typeof to === 'string' ? Edits.to(sourceCode, node, to, captures) : to;
    const values = { ...Object.fromEntries(Object.entries(captures).map(([label, held]) => [label.slice(1), 'text' in held ? held.text : sourceCode.getText(held)])), ...data };
    const fix = edit !== undefined && typeof message === 'object' && 'fix' in message ? edit : undefined;
    const suggestion = edit !== undefined && typeof message === 'object' && 'suggest' in message ? edit : undefined;
    context.report({ node, messageId, data: values, ...(fix !== undefined && { fix }), ...(suggestion !== undefined && { suggest: [{ messageId, data: values, fix: suggestion }] }) });
};

const visitors = <M extends string>(context: Context, { check = {}, member, messages, templates = [], uses = {} }: Definition<M>) => {
    const run =
        <N extends ESTree.Node>(handler: Handler<N, M>) =>
        (node: N): void =>
            handler(node, context).forEach((group) => ('node' in group ? [group] : group).forEach((finding) => report(context, messages, finding)));
    const rows = Map.groupBy(templates, ({ from }) => Templates.root(from));
    const rewrite = (root: string) =>
        run((node) =>
            (rows.get(root) ?? [])
                .values()
                .flatMap(({ from, when, ...row }) => {
                    const captures = Templates.match(context.sourceCode, from, node);
                    return captures === undefined || when?.(captures, context.sourceCode) === false ? [] : [{ node, captures, ...row }];
                })
                .take(1)
                .toArray(),
        );
    const visits = [
        ...Object.entries<Handler<ESTree.Node, M> | undefined>(check).flatMap(([key, handler]) => (handler === undefined ? [] : [[key, run(handler)] as const])),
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
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Rule = {
    family: <const M extends Readonly<Record<string, string>>>(url: string, rules: { readonly [K in keyof M]: Definition<M[K]> }): Readonly<Record<string, CreateOnceRule>> =>
        Object.fromEntries(
            Object.entries<Definition<string>>(rules).map(([id, rule]) => {
                const { type, description, messages, schema, defaultOptions } = rule;
                const held = Object.values(messages).filter((message) => typeof message === 'object');
                const docs = { description, url: manifest.page(posix.join(posix.dirname(posix.relative(ROOT, new URL(url).pathname)), id)) };
                return [
                    id,
                    {
                        meta: {
                            type,
                            docs,
                            messages: Object.fromEntries(Object.entries(messages).map(([key, message]) => [key, read(message)])),
                            hasSuggestions: held.some((message) => 'suggest' in message),
                            ...(held.some((message) => 'fix' in message) && { fixable: 'code' }),
                            ...(schema !== undefined && { schema }),
                            ...(defaultOptions !== undefined && { defaultOptions }),
                        },
                        createOnce: (context) => visitors(context, rule),
                    },
                ];
            }),
        ),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Rule };
