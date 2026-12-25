import { findPackageJSON } from 'node:module';
import { dirname } from 'node:path';
import { runInNewContext } from 'node:vm';
import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer as platform } from '@effect/platform-node/NodeServices';
import { WebSocket } from '@effect/platform-node/NodeWS';
import { assert, layer } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { Declarations } from '@rasm/atelier/declarations';
import { makeLinkedPlugins } from '@rasm/atelier/linked-plugins';
import { makeScriptRunner } from '@rasm/atelier/script-runner';
import { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Server } from '@rasm/mcp/server';
import { ToolCall } from '@rasm/mcp/tool-call';
import { Containment } from '@rasm/object-model/containment';
import { TypeScriptDeclarations } from '@rasm/object-model/typescript-declarations.node';
import { fakeRequire } from '@rasm/testing-adobe/fake-require';
import { fakeUxpHost } from '@rasm/testing-adobe/fake-uxp-host';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { UxpApplication } from '@rasm/uxp/application';
import { UxpLink } from '@rasm/uxp/link';
import { UxpPackage } from '@rasm/uxp/package.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Array, Context, Effect, Formatter, Hash, Layer, MutableRef, Option, Queue, Record, Ref, Result, Schema, Stream, Struct } from 'effect';
import { McpServer } from 'effect/ai';
import { HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEvent = Schema.encodeEffect(Schema.toCodecJson(AutomationRpcs.Event));
const decodeLanguage = Schema.decodeUnknownOption(Schema.Struct({ language: Schema.TaggedStruct('enumerator', { name: Schema.String }) }));
const decodeText = Schema.decodeUnknownEffect(Schema.String);
const decodeReply = Schema.decodeUnknownEffect(Schema.Json);
const unexpected = () => Effect.die(new Error('unexpected request'));

const dictionaryOf = (suite: string, name: string, languages: readonly string[] = []) => {
    const command = { name, code: 'miscdosc', parameters: [{ name: 'language', code: 'lang', types: ['script language'], list: false, enumerators: languages.map((code) => ({ name: code, code })) }] };
    return Installation.ScriptingDictionary.make({ ...Struct.Record(['class', 'record-type', 'value-type', 'enumeration'], []), suite: [{ name: 'Scripting', code: suite }], command: [command], script: Option.some(command) });
};
const install = (product: string, name: string, version: string, { dictionaries = [], command = () => undefined }: { readonly dictionaries?: readonly Effect.Effect<typeof Installation.ScriptingDictionary.Type, AutomationError>[]; readonly command?: (text: string, language: Option.Option<string>) => unknown } = {}) => {
    const identity = { url: new URL(`file:///Applications/${name}.app/`), identifier: product, name };
    return {
        application: ApplicationCatalog.Application.make({ ...identity, product, version: Option.some(version), channel: Option.none(), drivenBy: Option.none(), activationPolicy: 'regular' }),
        watched: Instance.Watched.make({ ...identity, instance: Instance.fields.instance.make(`${Math.abs(Hash.string(name))}@1`), language: 'en', state: Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, windows: [] }), listeningPorts: Result.succeed([]) }),
        dictionaries,
        command,
    };
};

// --- [FIXTURES] ------------------------------------------------------------------------

const PHOTOSHOP = { app: { activeDocument: { name: 'poster.psd' }, displayDialogs: 'ALL' }, DialogModes: { NO: 'NO' } };
const INDESIGN = { app: { activeDocument: { name: 'menu.indd' }, scriptPreferences: {}, doScript: (step: () => void) => step() }, ...Struct.Record(['MeasurementUnits', 'ScriptLanguage', 'UndoModes', 'UserInteractionLevels'], {}) };
const ILLUSTRATOR = { app: { userInteractionLevel: 'DISPLAYALERTS' }, UserInteractionLevel: { DONTDISPLAYALERTS: 'DONTDISPLAYALERTS' } };
const ACROBAT = { ...Struct.Record(['event', 'security', 'spell', 'util', 'Report'], {}), app: { alert: () => 'shown' }, documentFileName: 'form.pdf' };
const WRITTEN = Result.succeed([new URL('file:///Users/artist/menu.pdf')]);

const extendScript = (globals: object) => (text: string) => runEcmaScript(text, 3, globals);
const LANGUAGES: Record.ReadonlyRecord<string, (text: string) => unknown> = {
    JSLg: extendScript(INDESIGN),
    USLg: (text) => {
        const reply = MutableRef.make<unknown>(undefined);
        runInNewContext(text, { require: fakeRequire({ indesign: INDESIGN, uxp: { script: { setResult: (answer: string) => MutableRef.set(reply, answer) } } }) });
        return MutableRef.get(reply);
    },
};
const doJavaScript = Effect.succeed(dictionaryOf('miscsuite', 'do javascript'));
const inDesign = (...languages: readonly string[]) => ({
    dictionaries: [Effect.succeed(dictionaryOf('miscsuite', 'do script', languages))],
    command: (text: string, language: Option.Option<string>) =>
        Option.getOrThrowWith(
            Option.flatMap(language, (code) => Record.get(LANGUAGES, code)),
            () => new SyntaxError('AppleScript, the language of an event that names none, reads no JavaScript'),
        )(text),
});

const INSTALLED = {
    photoshop2027: install('PHSP', 'Adobe Photoshop 2027', '28.0.0'),
    photoshopBeta: install('PHSP', 'Adobe Photoshop (Beta)', '27.11.0'),
    photoshop2026: install('PHSP', 'Adobe Photoshop 2026', '27.9.0', { dictionaries: [doJavaScript], command: extendScript(PHOTOSHOP) }),
    inDesignBeta: install('IDSN', 'Adobe InDesign (Beta)', '22.0.0', inDesign('JSLg', 'USLg')),
    inDesign2026: install('IDSN', 'Adobe InDesign 2026', '21.5.0', inDesign('JSLg', 'USLg')),
    inDesign2022: install('IDSN', 'Adobe InDesign 2022', '17.4.0', inDesign('JSLg')),
    illustratorBeta: install('ILST', 'Adobe Illustrator (Beta)', '31.0.0', { dictionaries: [doJavaScript], command: extendScript(ILLUSTRATOR) }),
    illustrator2026: install('ILST', 'Adobe Illustrator 2026', '30.0.0', { dictionaries: [Effect.fail(AutomationError.of({ _tag: 'unanswered' }, 'dictionary request')), doJavaScript], command: extendScript(ILLUSTRATOR) }),
    acrobat: install('com.adobe.Acrobat.Pro', 'Adobe Acrobat', '26.1.0', { dictionaries: [Effect.succeed(dictionaryOf('CARO', 'do script'))], command: (text) => runEcmaScript(text, 5, ACROBAT) }),
    afterEffectsBeta: install('AEFT', 'Adobe After Effects (Beta)', '27.0.0'),
    premierePro2026: install('PPRO', 'Adobe Premiere Pro 2026', '26.0.0', { dictionaries: [Effect.fail(AutomationError.of({ _tag: 'reported', code: 'undeclared' }, 'scripting dictionary'))] }),
    mediaEncoder2026: install('AME', 'Adobe Media Encoder 2026', '26.0.0', { dictionaries: [Effect.succeed({ ...dictionaryOf('core', 'open'), script: Option.none() })] }),
};
const PLUGINS = {
    PS: [
        { pluginId: 'app.suite.photoshop', status: 'enabled', hostMinVersion: '27.11.0' },
        { pluginId: 'app.suite.photoshop.retired', status: 'disabled', hostMinVersion: '25.0.0' },
        { pluginId: 'app.suites.photoshop', status: 'enabled', hostMinVersion: '25.0.0' },
        { pluginId: 'app.suite.photoshop.unversioned', status: 'enabled' },
    ],
    ID: [{ pluginId: 'app.suite.indesign', status: 'enabled', hostMinVersion: '22.0.0' }],
    aftereffects: [{ pluginId: 'app.suite.aftereffects', status: 'enabled', hostMinVersion: '27.0.0' }],
};

// --- [SERVICES] ------------------------------------------------------------------------

class Mac extends Context.Service<Mac>()('@rasm/test-atelier/server/script-runner.test/Mac', {
    make: Effect.fnUntraced(function* (pushes: Queue.Queue<typeof AutomationRpcs.Event.Type>, handed: Ref.Ref<readonly object[]>) {
        const { address } = yield* HttpServer.HttpServer;
        const links = yield* UxpPeer.listen({ protocols: [] });
        assertTrue(NetAddress.isInetAddress(address), 'UXP peer listener must bind to IP address');
        const plugins = yield* makeLinkedPlugins(links, 'app.suite');
        const [runScript, home] = yield* Effect.all([makeScriptRunner(plugins), temporaryFolder(Record.mapEntries(PLUGINS, (installed, app) => [`Library/Application Support/Adobe/UXP/PluginsInfo/v1/${app}.json`, Formatter.formatJson({ plugins: installed })]))]);
        return {
            link: Effect.fnUntraced(function* ({ application }: Pick<typeof INSTALLED.acrobat, 'application'>, { serves, id = 'app.suite.photoshop' }: { readonly serves: 'scripts' | 'pictures' | 'nothing'; readonly id?: string }) {
                const bundle = Effect.succeed(application.url);
                const contracts = {
                    scripts: UxpApplication.layer({ bundle, execute: (code, label) => Effect.andThen(Ref.update(handed, Array.append({ plugin: application.name, label })), new Containment({}, {}).evaluate(code, { scope: { require: fakeRequire({ photoshop: PHOTOSHOP }) } })) }),
                    pictures: UxpApplication.layer({ bundle, render: () => Effect.void }),
                    nothing: UxpApplication.layer({ bundle }),
                };
                const plugin = Layer.succeed(UxpPlugin, { id, host: { app: 'PS' }, requiredPermissions: {} });
                const dial = Layer.succeed(Socket.WebSocketConstructor, (url) => new WebSocket(url, { headers: { origin: 'file://' } }));
                yield* UxpLink.layer({ url: new URL(`ws://127.0.0.1:${address.port}`) }).pipe(Layer.provide([Layer.provide(contracts[serves], fakeUxpHost), plugin, dial]), Layer.build);
                yield* links.waitFor(({ identity }) => identity.plugin === id && UxpPeer.runsIn(application)(identity));
            }),
            quit: ({ watched }: Pick<typeof INSTALLED.acrobat, 'watched'>) => Queue.offer(pushes, AutomationRpcs.Event.cases.instances.make({ read: Result.succeed(Record.values(INSTALLED).flatMap((each) => (each.watched.instance === watched.instance ? [] : [each.watched]))) })),
            run: ({ application, watched }: Pick<typeof INSTALLED.acrobat, 'application' | 'watched'>, code: string) => runScript(new ApplicationInterface({ application, watched, source: Effect.succeedNone }), code),
            findDrawing: (target: Pick<typeof INSTALLED.acrobat, 'application' | 'watched'>) => Effect.map(plugins.require(target, UxpPeer.Render), ({ identity }) => identity.plugin),
            call: Effect.fnUntraced(function* <A, E, R, E2, R2>(work: Effect.Effect<A, E, R>, meanwhile: Effect.Effect<unknown, E2, R2>) {
                yield* Ref.set(handed, []);
                const services = yield* Effect.context<R2>();
                const running = yield* Effect.scope;
                const answer = yield* work.pipe(
                    Effect.updateService(ToolCall, (call) => ({
                        ...call,
                        returnEarly: (ends) =>
                            ends.pipe(
                                Stream.runForEach((early) => Ref.update(handed, Array.append({ early }))),
                                Effect.andThen(meanwhile.pipe(Effect.provideContext(services), Effect.forkIn(running))),
                                Effect.asVoid,
                            ),
                    })),
                    Effect.provideService(UxpPackage.Machine, { platform: 'darwin', home }),
                    Effect.result,
                );
                return { answer, handed: yield* Ref.get(handed) };
            }),
        };
    }),
}) {
    static readonly layer = Effect.gen(function* () {
        const [pushes, handed, unread] = yield* Effect.all([Queue.unbounded<typeof AutomationRpcs.Event.Type>(), Ref.make<readonly object[]>([]), Ref.make(Record.fromIterableWith(Record.values(INSTALLED), ({ application, dictionaries }) => [application.url.href, dictionaries]))]);
        yield* Queue.offerAll(pushes, [AutomationRpcs.Event.cases.installations.make({ installations: Record.values(INSTALLED).map(({ application }) => application), unreadable: [] }), AutomationRpcs.Event.cases.instances.make({ read: Result.succeed(Record.values(INSTALLED).map(({ watched }) => watched)) })]);
        const handlers = AutomationRpcs.toLayer({
            ...Struct.Record(['installations', 'installation', 'installationsOpening', 'pasteboard', 'watch', 'release', 'activate', 'quit', 'interface', 'query', 'actions', 'intern', 'act', 'capture', 'screen', 'scale', 'diagnostics'], unexpected),
            launch: () => Stream.die(new Error('unexpected launch')),
            subscribe: () => Stream.fromQueue(pushes).pipe(Stream.mapEffect((event) => Effect.orDie(encodeEvent(event)))),
            dictionary: ({ url }) => Ref.modify(unread, (dictionaries) => [Array.head(dictionaries[url.href] ?? []), Record.map(dictionaries, (left, href) => (href === url.href ? Array.drop(left, 1) : left))]).pipe(Effect.flatMap(Option.getOrElse(unexpected))),
            execute: Effect.fnUntraced(function* ({ instance, arguments: { direct, ...eventArguments } }) {
                const { application, command } = yield* Array.findFirst(Record.values(INSTALLED), ({ watched }) => watched.instance === instance).pipe(Effect.fromOption, Effect.orDie);
                yield* Ref.update(handed, Array.append({ command: application.name, eventArguments }));
                const text = yield* Effect.orDie(decodeText(direct));
                const answered = yield* Effect.try({
                    try: () =>
                        command(
                            text,
                            Option.map(decodeLanguage(eventArguments), ({ language }) => language.name),
                        ),
                    catch: (cause) => AutomationError.classify(cause),
                });
                return { reply: yield* Effect.orDie(decodeReply(answered)), written: WRITTEN };
            }),
        });
        const client = AutomationClient.layerHandlers.pipe(Layer.provide(handlers));
        const typings = TypeScriptDeclarations.layerBundled(dirname(findPackageJSON('@rasm/atelier', import.meta.url) ?? ''));
        const declarations = Server.layer({ name: 'atelier', version: '0.1.0', registrations: Declarations.layer }).pipe(Layer.provide([McpServer.McpServer.layer, AdobeInstallation.layer(), typings, layerAead, layerSecureRandom]));
        return HttpRouter.serve(Layer.effect(Mac, Mac.make(pushes, handed)), { disableLogger: true, disableListenLog: true }).pipe(Layer.provide(declarations), Layer.provide([client, layerTest]));
    }).pipe(Layer.unwrap);
    static readonly linked = Layer.effectDiscard(Mac.use(({ link }) => Effect.all([link(INSTALLED.photoshop2027, { serves: 'scripts' }), link(INSTALLED.photoshop2026, { serves: 'nothing' })], { discard: true }))).pipe(Layer.provideMerge(Mac.layer), Layer.provideMerge(platform));
}

// --- [TESTS] ---------------------------------------------------------------------------

layer(Mac.linked, { excludeTestServices: true })('makeScriptRunner', (it) => {
    it.effect.each([
        {
            state: 'its plug-in linked',
            target: INSTALLED.photoshop2027,
            body: "const { app } = require('photoshop');\nreturn await Promise.resolve(app.activeDocument.name);",
            answer: { result: Option.some('poster.psd') },
            handed: [{ plugin: 'Adobe Photoshop 2027', label: "Run const { app } = require('photoshop');" }],
        },
        {
            state: 'its plug-in installed and linking late',
            target: INSTALLED.photoshopBeta,
            body: "return await Promise.resolve(require('photoshop').app.activeDocument.name);",
            answer: { result: Option.some('poster.psd') },
            handed: [{ early: { application: 'Adobe Photoshop (Beta)', route: 'Unlinked' } }, { plugin: 'Adobe Photoshop (Beta)', label: "Run return await Promise.resolve(require('photoshop').app.activeDocument.name);" }],
        },
        { state: 'a plug-in installed for a newer version', target: INSTALLED.photoshop2026, body: 'return app.activeDocument.name;', answer: { result: Option.some('poster.psd'), written: WRITTEN }, handed: [{ command: 'Adobe Photoshop 2026', eventArguments: {} }] },
        {
            state: 'no plug-in and a language parameter',
            target: INSTALLED.inDesign2026,
            body: "return require('indesign').app.activeDocument.name;",
            answer: { result: Option.some('menu.indd'), written: WRITTEN },
            handed: [{ command: 'Adobe InDesign 2026', eventArguments: { language: { _tag: 'enumerator', name: 'USLg' } } }],
        },
        {
            state: 'a language parameter and a plug-in that has not linked',
            target: INSTALLED.inDesignBeta,
            body: "return require('indesign').app.activeDocument.name;",
            answer: { result: Option.some('menu.indd'), written: WRITTEN },
            handed: [{ command: 'Adobe InDesign (Beta)', eventArguments: { language: { _tag: 'enumerator', name: 'USLg' } } }],
        },
        { state: 'a language parameter older than UXP scripts', target: INSTALLED.inDesign2022, body: 'return app.activeDocument.name;', answer: { result: Option.some('menu.indd'), written: WRITTEN }, handed: [{ command: 'Adobe InDesign 2022', eventArguments: { language: { _tag: 'enumerator', name: 'JSLg' } } }] },
        { state: 'an engine of its own', target: INSTALLED.illustratorBeta, body: 'return app.userInteractionLevel;', answer: { result: Option.some('DONTDISPLAYALERTS'), written: WRITTEN }, handed: [{ command: 'Adobe Illustrator (Beta)', eventArguments: {} }] },
        { state: 'suite CARO under an unregistered product', target: INSTALLED.acrobat, body: "return [this.documentFileName, app.alert('Save?', 0, 2)];", answer: { result: Option.some(['form.pdf', 3]), written: WRITTEN }, handed: [{ command: 'Adobe Acrobat', eventArguments: {} }] },
    ])(
        'runs a script in $target.application.name with $state',
        Effect.fnUntraced(function* ({ target, body, answer, handed }) {
            const { call, run, link } = yield* Mac;
            assert.deepStrictEqual(yield* call(run(target, body), link(target, { serves: 'scripts' })), { answer: Result.succeed(answer), handed });
        }),
    );

    it.effect.each([
        { reason: 'no dictionary', target: INSTALLED.premierePro2026, body: 'return 7;', message: 'scripting dictionary undeclared', handed: [] },
        { reason: 'no script command', target: INSTALLED.mediaEncoder2026, body: 'return 7;', message: 'No linked plugin or script command in the dictionary of Adobe Media Encoder 2026, candidates: open', handed: [] },
        { reason: 'an exit before its plug-in links', target: INSTALLED.afterEffectsBeta, body: 'return 7;', message: 'linked plugin of Adobe After Effects (Beta): unavailable', handed: [{ early: { application: 'Adobe After Effects (Beta)', route: 'Unlinked' } }] },
        { reason: 'a throw at line 2 of the body', target: INSTALLED.photoshop2027, body: "const stock: string = 'matte';\nthrow new Error(stock);", message: 'matte: thrown (2)', handed: [{ plugin: 'Adobe Photoshop 2027', label: "Run const stock: string = 'matte';" }] },
        {
            reason: 'a member its declarations lack',
            target: INSTALLED.photoshop2027,
            body: "const { app } = require('photoshop');\nreturn app.activeDocumemt;",
            message: "Adobe Photoshop 2027 declarations refused the body before it ran:\nline 2: Property 'activeDocumemt' does not exist on type 'Photoshop'. Did you mean 'activeDocument'?",
            handed: [],
        },
    ])(
        'fails a script in $target.application.name for $reason',
        Effect.fnUntraced(function* ({ target, body, message, handed }) {
            const { call, run, quit } = yield* Mac;
            const { answer, handed: received } = yield* call(run(target, body), quit(target));
            assert.deepStrictEqual([Result.mapError(answer, Struct.get('message')), received], [Result.fail(message), handed]);
        }),
    );

    it.effect(
        'reads a dictionary again after a failed read, and once for every script after',
        Effect.fnUntraced(function* () {
            const { call, run } = yield* Mac;
            const answers = yield* Effect.forEach(Array.range(1, 3), () => Effect.map(call(run(INSTALLED.illustrator2026, 'return 7;'), Effect.void), ({ answer }) => Result.mapBoth(answer, { onSuccess: Struct.get('result'), onFailure: Struct.get('message') })));
            assert.deepStrictEqual(answers, [Result.fail('dictionary request unanswered'), Result.succeed(Option.some(7)), Result.succeed(Option.some(7))]);
        }),
    );

    it.effect.each([
        { state: 'one about to link', linked: [], meanwhile: ['app.suite.photoshop'], handed: [{ early: { application: 'Adobe Photoshop (Beta)', route: 'Unlinked' } }] },
        { state: 'the first of two linked', linked: ['app.suite.photoshop', 'app.suite.photoshop.develop'], meanwhile: [], handed: [] },
    ])(
        'draws an object through $state',
        Effect.fnUntraced(function* ({ linked, meanwhile, handed }) {
            const { call, findDrawing, link } = yield* Mac;
            const linkAll = (ids: readonly string[]) => Effect.forEach(ids, (id) => link(INSTALLED.photoshopBeta, { serves: 'pictures', id }), { discard: true });
            yield* linkAll(linked);
            assert.deepStrictEqual(yield* call(findDrawing(INSTALLED.photoshopBeta), linkAll(meanwhile)), { answer: Result.succeed('app.suite.photoshop'), handed });
        }),
    );

    it.effect(
        'refuses to draw an object at once where the plug-in linked draws none',
        Effect.fnUntraced(function* () {
            const { call, findDrawing } = yield* Mac;
            const { answer, handed } = yield* call(findDrawing(INSTALLED.photoshop2027), Effect.void);
            assert.deepStrictEqual([Result.mapError(answer, Struct.get('message')), handed], [Result.fail('No linked plugin of Adobe Photoshop 2027 serving render'), []]);
        }),
    );
});
