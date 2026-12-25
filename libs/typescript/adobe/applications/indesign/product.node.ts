import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import type { AdobeProduct } from '@rasm/adobe-installation/product';
import { ShortcutNotation } from '@rasm/adobe-installation/shortcut-notation';
import { ScriptCompiler } from '@rasm/extendscript/script-compiler';
import { scriptRuntime } from '@rasm/extendscript/script-runtime';
import { UxpManifest } from '@rasm/uxp/manifest';
import { Array, Effect, FileSystem, Formatter, Option, Path, PathFilter, Predicate, Record, Schema, SchemaGetter, Stream } from 'effect';
import { Xml } from 'effect/encoding';
import type { InDesignDOMObject } from 'indesign-uxp-types/flat';
import { inDesignDeclarations } from '#/declarations.node';
import { scriptPreferences } from '#/script-preferences';
import { runInUndoStep } from '#/undo-step';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeShortcuts = Schema.decodeUnknownEffect(
    Schema.Array(
        Schema.Struct({
            'action-id': Schema.Struct({
                attributes: Schema.Struct({
                    value: Schema.TemplateLiteralParser([Schema.FiniteFromString, ' + ', Schema.FiniteFromString]).pipe(Schema.decodeTo(Schema.String, { decode: SchemaGetter.transform(([area, , offset]: readonly [number, ' + ', number]) => `${area + offset}`), encode: SchemaGetter.forbiddenEncoding })),
                }),
            }),
            context: Schema.Struct({ children: Schema.Tuple([Schema.String]) }),
            string: Schema.Struct({ children: Schema.Tuple([Schema.String]) }),
        }),
    ),
);
const decodeShortcut = Schema.decodeOption(ShortcutNotation);

// --- [COMPOSITION] ---------------------------------------------------------------------

const InDesignProduct = {
    code: UxpManifest.hosts.ID.product,
    declarations: () => inDesignDeclarations,
    tools: Effect.fnUntraced(function* (application: Pick<typeof AdobeInstallation.Application.Type, 'url' | 'urlSchemes' | 'version' | 'build'>) {
        const [path, files, { tools }] = yield* Effect.all([Path.Path, FileSystem.FileSystem, AdobeInstallation]);
        const root = path.join(path.dirname(yield* path.fromFileUrl(application.url)), 'Presets', 'InDesign Shortcut Sets');
        const sets = yield* files.glob(PathFilter.select('*/Default.indk', { dot: true }), { root });
        const listed = yield* Effect.forEach(sets, (file) => files.stream(path.join(root, file)).pipe(Stream.pipeThroughChannel(Xml.decode()), Stream.pipeThroughChannel(Xml.elements(['shortcut-set', 'shortcut'])), Stream.runCollect));
        const decoded = yield* decodeShortcuts(Array.map(Array.flatten(listed), ({ children }) => Record.fromEntries(children.flatMap((child) => (Predicate.isString(child) ? [] : [[child.name, child] as const])))));
        const bound = decoded.filter(({ context }) => context.children[0] === 'DefaultContext');
        return yield* tools(application, { stated: Array.getSomes(bound.map(({ 'action-id': { attributes }, string }) => Option.map(decodeShortcut(string.children[0]), (shortcut) => [attributes.value, { shortcut }] as const))) });
    }),
    script: {
        compiler: new ScriptCompiler({
            targets: UxpManifest.engine,
            lineOffset: 2,
            wrap: (body, label) =>
                [
                    `(() => { const { script } = require('uxp'); const answer = (reply) => script.setResult(encodeURIComponent(reply)); try {`,
                    `const runInUndoStep = ${String(runInUndoStep)}; const scriptPreferences = ${String(scriptPreferences)}; const indesign = require('indesign'); const previous = Error.prepareStackTrace; const lines = [];`,
                    scriptRuntime,
                    `Error.prepareStackTrace = (error, frames) => { lines.push(...frames.filter((frame) => frame.getScriptNameOrSourceURL() === 'body.js').map((frame) => frame.getLineNumber())); return String(error); };`,
                    `try { answer(runtime.ScriptRuntime.reply(() => host.ExtendScriptHost.preserve(indesign.app.scriptPreferences, scriptPreferences(indesign), () => runInUndoStep(indesign, () => { let value; try { value = new Function(${Formatter.formatJson(`return ${body}\n//# sourceURL=body.js`)})()(); } catch (error) { void error?.stack; throw { message: String(error?.message ?? error), number: error?.number, line: lines[0] }; }`,
                    `if (typeof value?.then === 'function') { value.then(undefined, () => undefined); throw { _tag: 'IllegalArgument', message: 'body returned a promise: do script runs synchronously' }; } return { result: value }; }, ${Formatter.formatJson(label)})), { describe: ${String(
                        (value: object): { readonly type: string; readonly specifier: string; readonly valid: boolean; readonly name?: string } | undefined => {
                            try {
                                const held: Partial<Pick<InDesignDOMObject<unknown>, 'constructorName' | 'isValid' | 'toSpecifier'>> & { readonly name?: unknown } = value;
                                const specifier = typeof held.toSpecifier === 'function' ? held.toSpecifier() : undefined;
                                return specifier === undefined || held.constructorName === undefined || held.isValid === undefined ? undefined : { type: held.constructorName, specifier, valid: held.isValid, ...(held.isValid && typeof held.name === 'string' && { name: held.name }) };
                            } catch {
                                return undefined;
                            }
                        },
                    )} }));`,
                    `} finally { Error.prepareStackTrace = previous; } } catch (error) { answer(JSON.stringify({ _tag: 'Thrown', message: String(error?.message ?? error), number: error?.number })); } })();`,
                ].join('\n'),
        }),
        language: 'USLg',
    },
} as const satisfies AdobeProduct;

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignProduct };
