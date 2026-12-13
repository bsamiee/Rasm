import { Exports } from '#/ast/exports';
import { Members } from '#/ast/members';
import { Nodes } from '#/ast/nodes';
import { Pipes } from '#/ast/pipes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const ROOTS = { ManagedRuntime: ['make'], Layer: ['launch'] };
const PROVIDERS = { Layer: ['effect', 'sync', 'succeed'], Effect: ['provideService', 'provideServiceEffect'] };

// --- [COMPOSITION] ---------------------------------------------------------------------

const preferServiceLayer = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Keep construction of a service with its owning layer',
    messages: { alias: 'This test layer returns the live layer. Use the live layer explicitly or supply an independent test implementation', layer: 'Export the layer from the module owning {{name}} and provide it at the composition root' },
    check: {
        PropertyDefinition: (node, { sourceCode }) => {
            const owner = node.parent.type === 'ClassBody' && node.static && /^(?:layer)?(?:Test|Mock|Stub|Fake)$/u.test(Nodes.key(node) ?? '') ? node.parent.parent : undefined;
            const value = node.value?.type === 'ArrowFunctionExpression' && node.value.params.length === 0 ? Nodes.returned(node.value) : node.value;
            const target = value?.type === 'MemberExpression' ? value.object : undefined;
            const live = Nodes.key(value);
            const same = target?.type === 'ThisExpression' || (target?.type === 'Identifier' && Scopes.definition(Scopes.resolve(sourceCode, target))?.node === owner);
            const entry = Nodes.isClass(owner) && same && (live === 'Live' || live === 'layer') ? owner.body.body.find((field) => field.type === 'PropertyDefinition' && field.static && Nodes.key(field) === live) : undefined;
            const source = entry?.type === 'PropertyDefinition' ? Scopes.origin(sourceCode, entry.value) : undefined;
            const stages = Pipes.steps(sourceCode, source);
            const constructs = Members.isCore(sourceCode, Nodes.head(stages[0] ?? source), { Layer: ['effect', 'effectContext', 'effectDiscard', 'empty', 'fresh', 'merge', 'mergeAll', 'mock', 'provide', 'provideMerge', 'succeed', 'succeedContext', 'suspend', 'sync', 'syncContext', 'unwrap'] });
            const annotated =
                entry?.type === 'PropertyDefinition' &&
                [node, entry].some(({ typeAnnotation }) => {
                    const type = typeAnnotation?.typeAnnotation;
                    return type?.type === 'TSTypeReference' && Members.isCore(sourceCode, type.typeName, { Layer: ['Layer'] });
                });
            return annotated || (constructs && stages.slice(1).every((step) => Members.isCore(sourceCode, Nodes.head(step), { Layer: ['provide', 'provideMerge', 'merge', 'fresh', 'orDie'] }))) ? [{ node, messageId: 'alias' }] : [];
        },
        Program: (_, { sourceCode, filename }) =>
            /\.(?:test|spec)\.[cm]?[jt]sx?$/u.test(filename)
                ? []
                : Members.uses(sourceCode, PROVIDERS)
                      .filter((member) => Members.isCore(sourceCode, member, PROVIDERS))
                      .flatMap((member) => {
                          const boundary = Nodes.closest(member, (site): site is typeof site => Nodes.isCallable(site) || (site.type === 'CallExpression' && Members.isCore(sourceCode, site.callee, ROOTS)));
                          const program = boundary?.parent;
                          const assembled = program?.type === 'CallExpression' && Members.isCore(sourceCode, program.callee, { Effect: ['gen'] }) ? Pipes.next(sourceCode, program) : undefined;
                          const unwrapped = assembled !== undefined && Members.isCore(sourceCode, assembled.callee, { Layer: ['unwrap'] }) ? assembled.node : undefined;
                          const root = boundary?.type === 'CallExpression' || (unwrapped !== undefined && Members.isCore(sourceCode, Pipes.next(sourceCode, unwrapped)?.callee, ROOTS));
                          const call = Nodes.call(member);
                          const value = call?.arguments.length === 1 ? Nodes.call(call)?.arguments[0] : call?.arguments.at(-1);
                          const lazy = Members.of(sourceCode, member)?.name === 'sync';
                          const factory = value?.type === 'CallExpression' ? value.callee : undefined;
                          const constructor = lazy ? value : factory;
                          const specifier = constructor?.type === 'Identifier' ? Scopes.definition(Scopes.resolve(sourceCode, constructor))?.node : undefined;
                          const imported = specifier?.type === 'ImportSpecifier' ? specifier : undefined;
                          const name = imported === undefined ? undefined : Exports.name(imported.imported);
                          return !root && constructor !== undefined && imported?.parent.type === 'ImportDeclaration' && name !== undefined && /^make[A-Z]/u.test(name) && /^(?:\.\.?|#)\//u.test(imported.parent.source.value) ? [{ node: constructor, messageId: 'layer', data: { name } }] : [];
                      }),
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { preferServiceLayer };
