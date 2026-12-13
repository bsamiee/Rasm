import { Exports } from '#/ast/exports';
import { Nodes } from '#/ast/nodes';
import { Scopes } from '#/ast/scopes';
import { Rule } from '#/rule';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DURABLE_OBJECTS = new Set(['ClusterDurableQueue', 'ClusterEntity', 'ClusterSingleton', 'ClusterWorkflow']);

// --- [COMPOSITION] ---------------------------------------------------------------------

const noReexport = Rule.make(import.meta.url, {
    type: 'suggestion',
    description: 'Report a second path to a name declared in another module',
    messages: { reexport: 'Readers import from the module declaring the name, remove the second path to it' },
    check: {
        ExportAllDeclaration: (node) => [{ node, messageId: 'reexport' }],
        Program: ({ body }, { sourceCode }) => {
            const forwarded = body.filter((node) => node.type === 'ExportNamedDeclaration').filter((node) => node.source !== null || node.specifiers.some(({ local }) => Scopes.definition(Scopes.resolve(sourceCode, local))?.type === 'ImportBinding'));
            const objects = forwarded.find(
                ({ source, exportKind, specifiers }) =>
                    source?.value === '@effect/platform-cloudflare/CloudflareDurableObjects' &&
                    exportKind === 'value' &&
                    specifiers.length === DURABLE_OBJECTS.size &&
                    specifiers.every(({ local, exported, exportKind: kind }) => kind === 'value' && Exports.name(local) === Exports.name(exported) && DURABLE_OBJECTS.has(Exports.name(local))),
            );
            const handler =
                objects === undefined
                    ? undefined
                    : forwarded.find(({ source, exportKind, specifiers }) => source !== null && exportKind === 'value' && specifiers.length === 1 && specifiers.every((entry) => entry.exportKind === 'value' && Exports.name(entry.local) === 'default' && Exports.name(entry.exported) === 'default'));
            const worker = handler !== undefined || (objects !== undefined && body.some((node) => node.type === 'ExportDefaultDeclaration'));
            const copied = Exports.list(sourceCode).flatMap(({ node, declared, binding, typeOnly }) => {
                const bindingNode = binding?.identifiers[0];
                const init = declared?.type === 'VariableDeclarator' && declared.parent.type === 'VariableDeclaration' && declared.parent.kind === 'const' ? declared.init : undefined;
                const unpacked = declared?.type === 'VariableDeclarator' && declared.id.type === 'ObjectPattern' && declared.id.properties.some((property) => property.type === 'Property' && property.value === bindingNode && Nodes.key(property) !== undefined);
                const value = typeOnly ? undefined : Scopes.origin(sourceCode, node.type === 'ExportDefaultDeclaration' ? node.declaration : init);
                const direct = value?.type === 'MemberExpression' && !value.optional && Nodes.key(value) !== undefined;
                const receiver = direct ? Scopes.origin(sourceCode, value.object) : value;
                const imported = receiver === undefined ? undefined : Scopes.definition(Scopes.resolve(sourceCode, receiver));
                const namespace = imported?.node.type === 'ImportNamespaceSpecifier';
                const copiedName = imported?.type === 'ImportBinding' && (node.type === 'ExportDefaultDeclaration' ? namespace && !direct : (declared?.type === 'VariableDeclarator' && declared.id.type === 'Identifier' && !direct) || (namespace && (direct || unpacked)));
                return copiedName ? [node] : [];
            });
            return [...forwarded.filter((node) => !worker || (node !== objects && node !== handler)), ...copied].map((node) => ({ node, messageId: 'reexport' }));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noReexport };
