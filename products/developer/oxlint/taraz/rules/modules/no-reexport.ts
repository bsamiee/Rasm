import { Exports } from '#/ast/exports';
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
        ExportNamedDeclaration: (node, { sourceCode }) => {
            const forwarded = node.source !== null || node.specifiers.some(({ local }) => Scopes.definition(Scopes.resolve(sourceCode, local))?.type === 'ImportBinding');
            const objects =
                forwarded &&
                sourceCode.ast.body.find(
                    (entry) =>
                        entry.type === 'ExportNamedDeclaration' &&
                        entry.exportKind === 'value' &&
                        entry.source?.value === '@effect/platform-cloudflare/CloudflareDurableObjects' &&
                        entry.specifiers.length === DURABLE_OBJECTS.size &&
                        entry.specifiers.every(({ local, exported, exportKind }) => exportKind === 'value' && Exports.name(local) === Exports.name(exported) && DURABLE_OBJECTS.has(Exports.name(local))),
                );
            const [handler] = node.specifiers;
            const worker = objects && (objects === node || (node.source !== null && node.exportKind === 'value' && node.specifiers.length === 1 && handler?.exportKind === 'value' && Exports.name(handler.local) === 'default' && Exports.name(handler.exported) === 'default'));
            return forwarded && !worker ? [{ node, messageId: 'reexport' }] : [];
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noReexport };
