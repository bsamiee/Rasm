import { posix } from 'node:path';
import type { Context, CreateOnceRule, DiagnosticData, ESTree, Fix, RuleMeta } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Node } from '#/ast/node';
import { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { Template } from '#/ast/template';
import { manifest } from '#/manifest';

// --- [VALUES] --------------------------------------------------------------------------

const ROOT = new URL('.', import.meta.url).pathname;

// --- [TYPES] ---------------------------------------------------------------------------

type Finding<M extends string> = { readonly node: ESTree.Node; readonly messageId: M; readonly data?: DiagnosticData; readonly captures?: Parameters<Template['write']>[2]; readonly to?: string | readonly Fix[] | undefined };
type Findings<M extends string> = Finding<M> | false | undefined | readonly Findings<M>[];
type Handler<N, M extends string> = { check(node: N, program: Program, context: Context): Findings<M> }['check'];
type Row<M extends string> = { readonly messageId: M; readonly from: string; readonly to?: string | undefined };
type Definition<M extends string> = Pick<RuleMeta, 'defaultOptions' | 'schema'> &
    Required<Pick<RuleMeta, 'type'>> & {
        readonly description: string;
        readonly messages: Readonly<Record<M, string | { readonly fix: string } | { readonly suggest: string }>>;
        readonly templates?: readonly Row<NoInfer<M>>[];
        readonly rewrite?: { write(captures: NonNullable<ReturnType<Template['match']>>, program: Program, node: ESTree.Node, row: Row<NoInfer<M>>): string | false | undefined }['write'];
        readonly directives?: readonly string[];
        readonly uses?: Selector;
        readonly member?: Handler<ESTree.Node, NoInfer<M>>;
        readonly methods?: readonly string[];
        readonly call?: Handler<ReturnType<Program['methods']>[number], NoInfer<M>>;
        readonly check?: { readonly [K in ESTree.Node['type']]?: Handler<ESTree.Node & { readonly type: K }, NoInfer<M>> } & Readonly<Record<string, Handler<ESTree.Node, NoInfer<M>> | undefined>>;
    };

// --- [OPERATIONS] ----------------------------------------------------------------------

const listed = (findings: Findings<string>): readonly Finding<string>[] => (Array.isArray(findings) ? findings.flatMap(listed) : [findings].flatMap((finding) => (typeof finding === 'object' && 'node' in finding ? [finding] : [])));

const isTranslated = ({ options: [option], sourceCode }: Context, site: ESTree.Node): boolean => {
    const directives = typeof option === 'object' && option !== null && !Array.isArray(option) ? option['directives'] : undefined;
    return Array.isArray(directives) && (Node.isUnder(site, directives) || Program.of(sourceCode).isInjected(site));
};

const defineRules = <const M extends Readonly<Record<string, string>>>(url: string, rules: { readonly [K in keyof M]: Definition<M[K]> }): Readonly<Record<string, CreateOnceRule>> =>
    Object.fromEntries(
        Object.entries<Definition<string>>(rules).map(([id, { type, description, messages, directives, check = {}, member, methods = [], call, templates = [], rewrite, uses = {}, ...options }]) => {
            const rows = Map.groupBy(templates, ({ from }) => Template.of(from).root);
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
                                listed(handler(node, program, context))
                                    .filter((finding) => !isTranslated(context, finding.node))
                                    .forEach(({ node: site, messageId, data: given, captures = {}, to }) => {
                                        const kind = edits.get(messageId);
                                        const written = typeof to === 'string' ? Template.of(to).write(program, site, captures) : to;
                                        const fix = written !== undefined && Edits.keepsComments(program, written) ? () => [...written] : undefined;
                                        const data = { ...Object.fromEntries(Object.entries(captures).map(([label, piece]) => [label.slice(1), 'text' in piece ? piece.text : program.text(piece)])), ...given };
                                        context.report({ node: site, messageId, data, ...(fix !== undefined && kind === 'fix' && { fix }), ...(fix !== undefined && kind === 'suggest' && { suggest: [{ messageId, data, fix }] }) });
                                    });
                            };
                        const rewritten =
                            (alternatives: typeof templates): Handler<ESTree.Node, string> =>
                            (node, program) =>
                                alternatives
                                    .values()
                                    .flatMap((row) => {
                                        const captures = Template.of(row.from).match(program, node);
                                        const written = captures && { captures, to: rewrite === undefined ? row.to : rewrite(captures, program, node, row) };
                                        return written === undefined || written.to === false ? [] : [{ node, messageId: row.messageId, captures: written.captures, to: written.to }];
                                    })
                                    .take(1)
                                    .toArray();
                        const visit = <N extends ESTree.Node>(select: (program: Program) => readonly N[], handler: Handler<N, string>) => ['Program', () => select(Program.of(context.sourceCode)).forEach(run(handler))] as const;
                        const visits = [
                            ...Object.entries<Handler<ESTree.Node, string> | undefined>(check).flatMap(([key, handler]) => (handler === undefined ? [] : [[key, run(handler)] as const])),
                            ...(member === undefined ? [] : [visit((program) => program.members(uses), member)]),
                            ...(call === undefined ? [] : [visit((program) => program.methods(...methods), call)]),
                            ...rows.entries().map(([root, alternatives]) => {
                                const [module = '', name = ''] = root.split('.');
                                return visit((program) => (module === 'globalThis' ? program.globals(new Set([name])).flatMap(({ node }) => Node.access(node).call ?? []) : program.calls(module, name)), rewritten(alternatives));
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
