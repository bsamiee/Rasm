import type { Context, CreateOnceRule, DiagnosticData, ESTree, Fix, RuleMeta } from '@oxlint/plugins';
import { Edits } from '#/ast/edits';
import { Node } from '#/ast/node';
import { Program } from '#/ast/program';
import type { Selector } from '#/ast/selector';
import { Template } from '#/ast/template';
import { manifest } from '#/manifest';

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
        readonly program?: (program: Program, context: Context) => Findings<NoInfer<M>>;
        readonly uses?: Selector;
        readonly member?: Handler<ESTree.Node, NoInfer<M>>;
        readonly methods?: readonly string[];
        readonly call?: Handler<ReturnType<Program['methods']>[number], NoInfer<M>>;
        readonly check?: { readonly [K in ESTree.Node['type']]?: Handler<ESTree.Node & { readonly type: K }, NoInfer<M>> } & Readonly<Record<string, Handler<ESTree.Node, NoInfer<M>> | undefined>>;
    };

// --- [OPERATIONS] ----------------------------------------------------------------------

const defineRules = <const M extends Readonly<Record<string, string>>>(url: string, rules: { readonly [K in keyof M]: Definition<M[K]> }): Readonly<Record<string, CreateOnceRule>> =>
    Object.fromEntries(
        Object.entries<Definition<string>>(rules).map(([id, { type, description, messages, directives, program: inspect, check = {}, member, methods = [], call, templates = [], rewrite, uses = {}, ...options }]) => {
            const entries = Object.entries(messages);
            const docs = { description, url: manifest.page(url, id) };
            const texts = Object.fromEntries(entries.map(([key, message]) => [key, typeof message === 'string' ? message : Object.values(message).join('')]));
            const supports = (kind: 'fix' | 'suggest') => entries.some(([, message]) => typeof message === 'object' && kind in message);
            const directiveOptions = directives !== undefined && { schema: [{ type: 'object', properties: { directives: { type: 'array', items: { type: 'string' } } }, additionalProperties: false }], defaultOptions: [{ directives: [...directives] }] };
            return [
                id,
                {
                    meta: { type, docs, messages: texts, hasSuggestions: supports('suggest'), ...(supports('fix') && { fixable: 'code' }), ...options, ...directiveOptions },
                    createOnce: (context) => {
                        const run =
                            <N extends ESTree.Node>(handler: Handler<N, string>) =>
                            (node: N): void => {
                                const program = Program.of(context.sourceCode);
                                const [option] = context.options;
                                const translated = typeof option === 'object' && option !== null && !Array.isArray(option) ? option['directives'] : undefined;
                                flatten(handler(node, program, context))
                                    .filter((finding) => !Array.isArray(translated) || !(Node.isUnder(finding.node, translated) || isInjected(program, finding.node)))
                                    .forEach(({ node: site, messageId, data: details, captures = {}, to }) => {
                                        const message = messages[messageId];
                                        const replacement = typeof to === 'string' ? Template.of(to).write(program, site, captures) : to;
                                        const fix = replacement !== undefined && Edits.keepsComments(program, replacement) ? () => [...replacement] : undefined;
                                        const data = { ...Object.fromEntries(Object.entries(captures).map(([label, piece]) => [label.slice(1), 'text' in piece ? piece.text : program.source.getText(piece)])), ...details };
                                        context.report({ node: site, messageId, data, ...(fix !== undefined && typeof message === 'object' && 'fix' in message && { fix }), ...(fix !== undefined && typeof message === 'object' && 'suggest' in message && { suggest: [{ messageId, data, fix }] }) });
                                    });
                            };
                        const patterns = templates.map((row) => ({ row, pattern: Template.of(row.from) }));
                        const rewritten: Handler<ESTree.Node, string> = (node, program) =>
                            patterns
                                .values()
                                .flatMap(({ row, pattern }) => {
                                    const captures = pattern.match(program, node);
                                    const to = captures === undefined || rewrite === undefined ? row.to : rewrite(captures, program, node, row);
                                    return captures === undefined || to === false ? [] : [{ node, messageId: row.messageId, captures, to }];
                                })
                                .next().value;
                        const select = patterns.length === 0 ? undefined : Template.select(patterns.map(({ pattern }) => pattern));
                        const visitors = Object.fromEntries(Object.entries<Handler<ESTree.Node, string> | undefined>(check).flatMap(([key, handler]) => (handler === undefined ? [] : [[key, run(handler)]])));
                        const scan = run((_, program) => [
                            inspect?.(program, context),
                            member !== undefined && program.members(uses).map((node) => member(node, program, context)),
                            call !== undefined && program.methods(...methods).map((node) => call(node, program, context)),
                            select?.(program).map((node) => rewritten(node, program, context)),
                        ]);
                        return [inspect, member, call, select].some((handler) => handler !== undefined) ? { ...visitors, Program: scan } : visitors;
                    },
                },
            ];
        }),
    );

const flatten = (findings: Findings<string>): readonly Finding<string>[] => {
    const present = findings === false || findings === undefined ? [] : findings;
    return 'node' in present ? [present] : present.flatMap(flatten);
};

const isInjected = (program: Program, node: ESTree.Node): boolean => {
    const callable = Node.closest(node, Node.isCallable);
    const variable = program.variable(Node.as(callable, 'FunctionDeclaration')?.id) ?? (callable && program.binding(callable));
    const isScript = (site: ESTree.Node): boolean => Node.key(site.parent) === 'func' && Node.key(Node.owner(Node.owner(site.parent, 'ObjectExpression', 'properties'), 'CallExpression', 'arguments')?.callee) === 'executeScript';
    return callable !== undefined && ([callable, ...program.reads(variable)].some(isScript) || isInjected(program, callable));
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { defineRules };
