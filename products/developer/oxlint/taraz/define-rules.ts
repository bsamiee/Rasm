import { posix } from 'node:path';
import type { Context, CreateOnceRule, DiagnosticData, ESTree, Fix, RuleMeta } from '@oxlint/plugins';
import { Edits, type Pieces } from '#/ast/edits';
import { Nodes } from '#/ast/nodes';
import { Program, type Selector } from '#/ast/program';
import { type Captures, Templates } from '#/ast/templates';
import { manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const ROOT = new URL('.', import.meta.url).pathname;

// --- [TYPES] ---------------------------------------------------------------------------

type Finding<M extends string> = { readonly node: ESTree.Node; readonly messageId: M; readonly data?: DiagnosticData; readonly captures?: Pieces; readonly to?: string | readonly Fix[] | undefined };
type Findings<M extends string> = Finding<M> | false | undefined | readonly Findings<M>[];
type Handler<N, M extends string> = { check(node: N, program: Program, context: Context): Findings<M> }['check'];
type Definition<M extends string> = Pick<RuleMeta, 'defaultOptions' | 'schema'> &
    Required<Pick<RuleMeta, 'type'>> & {
        readonly description: string;
        readonly messages: Readonly<Record<M, string | { readonly fix: string } | { readonly suggest: string }>>;
        readonly templates?: readonly { readonly messageId: NoInfer<M>; readonly from: string; readonly to?: string; readonly when?: (captures: Captures, program: Program, node: ESTree.Node) => boolean }[];
        readonly directives?: readonly string[];
        readonly uses?: Selector;
        readonly member?: Handler<ESTree.Node, NoInfer<M>>;
        readonly check?: { readonly [K in ESTree.Node['type']]?: Handler<ESTree.Node & { readonly type: K }, NoInfer<M>> } & Readonly<Record<string, Handler<ESTree.Node, NoInfer<M>> | undefined>>;
    };

// --- [OPERATIONS] ----------------------------------------------------------------------

const listed = (findings: Findings<string>): readonly Finding<string>[] => {
    const own = typeof findings === 'object' && 'node' in findings ? [findings] : [];
    return Array.isArray(findings) ? findings.flatMap(listed) : own;
};

const isTranslated = ({ options: [option] }: Context, site: ESTree.Node): boolean => {
    const directives = typeof option === 'object' && option !== null && !Array.isArray(option) ? option['directives'] : undefined;
    return Array.isArray(directives) && Nodes.isUnder(site, directives);
};

const defineRules = <const M extends Readonly<Record<string, string>>>(url: string, rules: { readonly [K in keyof M]: Definition<M[K]> }): Readonly<Record<string, CreateOnceRule>> =>
    Object.fromEntries(
        Object.entries<Definition<string>>(rules).map(([id, { type, description, messages, directives, check = {}, member, templates = [], uses = {}, ...options }]) => {
            const rows = Map.groupBy(templates, ({ from }) => Templates.root(from));
            const edits = new Map(Object.entries(messages).flatMap(([key, message]) => (typeof message === 'string' ? [] : [[key, 'fix' in message ? 'fix' : 'suggest'] as const])));
            const kinds = new Set(edits.values());
            const docs = { description, url: manifest.page(posix.join(posix.dirname(posix.relative(ROOT, new URL(url).pathname)), id)) };
            const texts = Object.fromEntries(Object.entries(messages).map(([key, message]) => [key, typeof message === 'string' ? message : Object.values(message).join('')]));
            const opening = directives !== undefined && { schema: [{ type: 'object', properties: { directives: { type: 'array', items: { type: 'string' } } }, additionalProperties: false }], defaultOptions: [{ directives: [...directives] }] };
            return [
                id,
                {
                    meta: { type, docs, messages: texts, hasSuggestions: kinds.has('suggest'), ...(kinds.has('fix') && { fixable: 'code' }), ...options, ...opening },
                    createOnce: (context) => {
                        const run =
                            <N extends ESTree.Node>(handler: Handler<N, string>) =>
                            (node: N): void => {
                                const program = Program.of(context.sourceCode);
                                [handler(node, program, context)]
                                    .flatMap(listed)
                                    .filter((finding) => !isTranslated(context, finding.node))
                                    .forEach(({ node: site, messageId, data: given, captures = {}, to }) => {
                                        const kind = edits.get(messageId);
                                        const written = typeof to === 'string' ? Edits.to(program, site, to, captures) : to;
                                        const fix = written !== undefined && Edits.keepsComments(program, written) ? () => [...written] : undefined;
                                        const data = { ...Object.fromEntries(Object.entries(captures).map(([label, piece]) => [label.slice(1), 'text' in piece ? piece.text : program.text(piece)])), ...given };
                                        context.report({ node: site, messageId, data, ...(fix !== undefined && kind === 'fix' && { fix }), ...(fix !== undefined && kind === 'suggest' && { suggest: [{ messageId, data, fix }] }) });
                                    });
                            };
                        const rewrite =
                            (held: typeof templates): Handler<ESTree.Node, string> =>
                            (node, program) =>
                                held
                                    .values()
                                    .flatMap(({ from, when, ...row }) => {
                                        const captures = Templates.match(program, from, node);
                                        return captures === undefined || when?.(captures, program, node) === false ? [] : [{ node, captures, ...row }];
                                    })
                                    .take(1)
                                    .toArray();
                        const visit = (select: (program: Program) => readonly ESTree.Node[], handler: Handler<ESTree.Node, string>) => ['Program', () => select(Program.of(context.sourceCode)).forEach(run(handler))] as const;
                        const visits = [
                            ...Object.entries<Handler<ESTree.Node, string> | undefined>(check).flatMap(([key, handler]) => (handler === undefined ? [] : [[key, run(handler)] as const])),
                            ...(member === undefined ? [] : [visit((program) => program.members(uses), member)]),
                            ...rows.entries().map(([root, held]) => {
                                const [module = '', name] = root.split('.');
                                return name === undefined ? ([root, run(rewrite(held))] as const) : visit((program) => program.calls({ [module]: [name] }), rewrite(held));
                            }),
                        ];
                        return Object.fromEntries(
                            Map.groupBy(visits, ([key]) => key)
                                .entries()
                                .map(([key, group]) => [key, (node: ESTree.Node): void => group.forEach(([, handle]) => handle(node))]),
                        );
                    },
                },
            ];
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { defineRules };
