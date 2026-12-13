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
            return forwarded.flatMap((node) => (worker && (node === objects || node === handler) ? [] : [{ node, messageId: 'reexport' as const }]));
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { noReexport };
