import { findPackageJSON } from 'node:module';
import { dirname } from 'node:path';
import { runInNewContext } from 'node:vm';
import { layerAead, layerSecureRandom } from '@effect/platform-node/NodeCrypto';
import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { layer } from '@effect/platform-node/NodeServices';
import { WebSocket } from '@effect/platform-node/NodeWS';
import { assert, it } from '@effect/vitest';
import { assertTrue } from '@effect/vitest/utils';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { Declarations } from '@rasm/atelier/declarations';
import { makeLinkedPlugins } from '@rasm/atelier/linked-plugins';
import { makeScriptRunner } from '@rasm/atelier/script-runner';
import { ApplicationInterface } from '@rasm/automation-tools/application-interface';
import { AppleEventValue } from '@rasm/macos-automation/application/apple-event';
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
import { UxpManifest } from '@rasm/uxp/manifest';
import { UxpPackage } from '@rasm/uxp/package.node';
import { UxpPeer } from '@rasm/uxp/peer';
import { UxpPlugin } from '@rasm/uxp/plugin';
import { Array, Clock, Context, Duration, Effect, Formatter, Hash, Layer, MutableRef, Option, Queue, Record, Ref, Result, Schema, type Scope, Stream, Struct } from 'effect';
import { McpServer } from 'effect/ai';
import { HttpRouter, HttpServer } from 'effect/http';
import { NetAddress } from 'effect/net';
import { Socket } from 'effect/socket';
import { TestClock } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEvent = Schema.encodeEffect(Schema.toCodecJson(AutomationRpcs.Event));
const decodeLanguage = Schema.decodeUnknownOption(Schema.TaggedStruct('enumerator', { name: Schema.String }));
const decodeText = Schema.decodeUnknownEffect(Schema.String);
const decodeReply = Schema.decodeUnknownEffect(AppleEventValue);
const unexpected = () => Effect.die(new Error('unexpected request'));

const dictionaryOf = (suite: string, command: typeof Installation.ScriptingDictionary.Type.command, scriptCandidates = command) =>
    Installation.ScriptingDictionary.make({ ...Struct.Record(['class', 'record-type', 'value-type', 'enumeration'], []), suite: [{ name: 'Scripting', code: suite }], command, scriptCandidates });

const install = (
    product: string,
    name: string,
    version: string,
    {
        dictionaries = [],
        evaluate = () => undefined,
        generation = `${Math.abs(Hash.string(name))}@1`,
    }: { readonly dictionaries?: readonly Effect.Effect<typeof Installation.ScriptingDictionary.Type, AutomationError>[]; readonly evaluate?: (text: string, language: Option.Option<string>) => unknown; readonly generation?: string } = {},
) => {
    const identity = { url: new URL(`file:///Applications/${name}.app/`), identifier: product, name };
    return {
        application: ApplicationCatalog.Application.make({ ...identity, product, version: Option.some(version), channel: Option.none(), drivenBy: Option.none(), activationPolicy: 'regular' }),
        watched: Instance.Watched.make({ ...identity, instance: Instance.fields.instance.make(generation), language: 'en', state: Instance.State.cases.running.make({ active: false, status: { _tag: 'responding' }, windows: [] }), listeningPorts: Result.succeed([]) }),
        dictionaries,
        evaluate,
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
const direct = { name: 'direct', code: '----', types: ['text'], list: false, optional: false, enumerators: [] };
const javascript = { name: 'do javascript', code: 'miscDjxM', parameters: [{ ...direct, name: 'with arguments', code: 'jarg', list: true, optional: true }, direct] };
const doJavaScript = Effect.succeed(dictionaryOf('misc', [javascript]));
const inDesign = (code: string, languages: readonly string[], keyword = 'lang', optional = true) => ({
    dictionaries: [Effect.succeed(dictionaryOf(code.slice(0, 4), [{ name: 'do script', code, parameters: [{ name: 'language', code: keyword, types: ['script language'], list: false, optional, enumerators: languages.map((language) => ({ name: `engine ${language}`, code: language })) }, direct] }]))],
    evaluate: (text: string, language: Option.Option<string>) =>
        Option.getOrThrowWith(
            Option.flatMap(language, (engine) => Record.get(LANGUAGES, engine)),
            () => new SyntaxError('AppleScript, the language of an event that names none, reads no JavaScript'),
        )(text),
});

const INSTALLED = {
    photoshop2027: install('PHSP', 'Adobe Photoshop 2027', '28.0.0'),
    photoshopBeta: install('PHSP', 'Adobe Photoshop (Beta)', '27.11.0'),
    photoshop2026: install('PHSP', 'Adobe Photoshop 2026', '27.9.0', { dictionaries: [doJavaScript], evaluate: extendScript(PHOTOSHOP) }),
    inDesignBeta: install('IDSN', 'Adobe InDesign (Beta)', '22.0.0', inDesign('miscdosc', ['JSLg', 'USLg'])),
    inDesign2026: install('IDSN', 'Adobe InDesign 2026', '21.5.0', inDesign('miscdosc', ['JSLg', 'USLg'])),
    inDesign2026Other: install('IDSN', 'Adobe InDesign 2026', '21.5.0', { ...inDesign('IDxxdosc', ['JSLg'], 'lng2', false), generation: '5101@2' }),
    inDesignAppleScript: install('IDSN', 'Adobe InDesign 2026', '21.5.0', { ...inDesign('miscdosc', ['ASLg']), generation: '5102@3' }),
    illustratorBeta: install('ILST', 'Adobe Illustrator (Beta)', '31.0.0', { dictionaries: [doJavaScript], evaluate: extendScript(ILLUSTRATOR) }),
    illustrator2026: install('ILST', 'Adobe Illustrator 2026', '30.0.0', { dictionaries: [Effect.fail(AutomationError.of({ _tag: 'unanswered' }, 'dictionary request')), doJavaScript, Effect.succeed(dictionaryOf('test', [{ ...javascript, code: 'testDjxM' }]))], evaluate: extendScript(ILLUSTRATOR) }),
    acrobat: install('com.adobe.Acrobat.Pro', 'Adobe Acrobat', '26.1.0', { dictionaries: [Effect.succeed(dictionaryOf('CARO', [javascript, { name: 'do script', code: 'CAROdosc', parameters: [direct] }]))], evaluate: (text) => runEcmaScript(text, 5, ACROBAT) }),
    afterEffectsBeta: install('AEFT', 'Adobe After Effects (Beta)', '27.0.0'),
    afterEffects2027: install('AEFT', 'Adobe After Effects 2027', '27.0.0'),
    afterEffects2026: install('AEFT', 'Adobe After Effects 2026', '26.0.0', { dictionaries: [doJavaScript], evaluate: () => 'malformed reply' }),
    premierePro2026: install('PPRO', 'Adobe Premiere Pro 2026', '26.0.0', { dictionaries: [Effect.fail(AutomationError.of({ _tag: 'reported', code: 'undeclared' }, 'scripting dictionary'))] }),
    mediaEncoder2026: install('AME', 'Adobe Media Encoder 2026', '26.0.0', { dictionaries: [Effect.succeed(dictionaryOf('core', [{ name: 'open', code: 'aevtodoc', parameters: [{ ...direct, types: ['file'] }] }], []))] }),
};

const discovery = ({ application, watched }: Pick<typeof INSTALLED.acrobat, 'application' | 'watched'>, prompting: boolean) => ({ dictionary: application.url.href, instance: watched.instance, prompting });

const execution = ({ watched }: Pick<typeof INSTALLED.acrobat, 'watched'>, command: string, eventArguments?: Record.ReadonlyRecord<string, Schema.Json>) => ({ execute: watched.instance, command, eventArguments: eventArguments ?? {} });

// --- [SERVICES] ------------------------------------------------------------------------

class Mac extends Context.Service<Mac>()('@rasm/test-atelier/server/script-runner.test/Mac', {
    make: Effect.fnUntraced(function* (pushes: Queue.Queue<typeof AutomationRpcs.Event.Type>, handed: Ref.Ref<readonly object[]>) {
        const { address } = yield* HttpServer.HttpServer;
        const links = yield* UxpPeer.listen({ protocols: [] });
        const url = new URL(NetAddress.formatUrlUnsafe(address, 'ws'));
        const dial = Layer.succeed(Socket.WebSocketConstructor, (href) => new WebSocket(href, { headers: { origin: 'file://' } }));
        const plugins = yield* makeLinkedPlugins(links, 'app.suite');
        const runScript = yield* makeScriptRunner(plugins);
        return {
            owner: plugins.owner,
            link: Effect.fnUntraced(function* ({ application }: Pick<typeof INSTALLED.acrobat, 'application'>, { serves, id = 'app.suite.photoshop', received = Effect.void }: { readonly serves: 'scripts' | 'pictures'; readonly id?: string; readonly received?: Effect.Effect<void> }) {
                const previous = yield* links.current;
                const app = yield* Effect.fromOption(Array.findFirst(Struct.keys(UxpManifest.hosts), (key) => UxpManifest.hosts[key].product === application.product));
                const bundle = Effect.succeed(application.url);
                const contracts = {
                    scripts: UxpApplication.layer({ bundle, execute: (code, label) => Ref.update(handed, Array.append({ plugin: application.name, label })).pipe(Effect.andThen(received), Effect.andThen(new Containment({}, {}).evaluate(code, { scope: { require: fakeRequire({ photoshop: PHOTOSHOP }) } }))) }),
                    pictures: UxpApplication.layer({ bundle, render: () => Effect.void }),
                };
                const plugin = Layer.succeed(UxpPlugin, { id, host: { app }, requiredPermissions: {} });
                yield* UxpLink.layer({ url }).pipe(Layer.provide([Layer.provide(contracts[serves], fakeUxpHost.platform), plugin, dial]), Layer.build);
                return yield* links.waitFor((peer) => !previous.includes(peer) && peer.identity.plugin === id && UxpPeer.runsIn(application)(peer.identity));
            }),
            quit: ({ watched }: Pick<typeof INSTALLED.acrobat, 'watched'>) => Queue.offer(pushes, AutomationRpcs.Event.cases.instances.make({ read: Result.succeed(Record.values(INSTALLED).flatMap((each) => (each.watched.instance === watched.instance ? [] : [each.watched]))) })),
            run: ({ application, watched }: Pick<typeof INSTALLED.acrobat, 'application' | 'watched'>, code: string, within?: Duration.Duration) => runScript(new ApplicationInterface({ application, watched, source: Effect.succeedNone }), code, within),
            findDrawing: (target: Pick<typeof INSTALLED.acrobat, 'application' | 'watched'>) => Effect.map(plugins.require(target, UxpPeer.Render), ({ identity }) => identity.plugin),
            call: Effect.fnUntraced(function* <A, E, R, E2, R2>(work: Effect.Effect<A, E, R>, meanwhile: Effect.Effect<unknown, E2, R2>) {
                const start = Effect.provideContext(Effect.forkScoped(meanwhile), yield* Effect.context<R2 | Scope.Scope>());
                const answer = yield* work.pipe(
                    Effect.updateService(ToolCall, (call) => ({
                        ...call,
                        addContent: (block) => (block.type === 'text' ? Ref.update(handed, Array.append({ text: block.text })) : call.addContent(block)),
                        returnEarly: (ends) =>
                            ends.pipe(
                                Stream.runForEach((early) => Ref.update(handed, Array.append({ early }))),
                                Effect.andThen(start),
                                Effect.asVoid,
                            ),
                    })),
                    Effect.result,
                );
                return { answer, handed: yield* Ref.getAndSet(handed, []) };
            }),
        };
    }),
}) {
    static readonly layer = Effect.gen(function* () {
        const hosts = Record.values(INSTALLED);
        const [pushes, handed, unread] = yield* Effect.all([Queue.unbounded<typeof AutomationRpcs.Event.Type>(), Ref.make<readonly object[]>([]), Ref.make(Record.fromIterableWith(hosts, ({ watched, dictionaries }) => [watched.instance, dictionaries]))]);
        const installations = Array.dedupeWith(
            hosts.map(({ application }) => application),
            (left, right) => left.url.href === right.url.href,
        );
        yield* Queue.offerAll(pushes, [AutomationRpcs.Event.cases.installations.make({ installations, unreadable: [] }), AutomationRpcs.Event.cases.instances.make({ read: Result.succeed(hosts.map(({ watched }) => watched)) })]);
        const handlers = AutomationRpcs.toLayer({
            ...Struct.Record(['installations', 'installation', 'installationsOpening', 'pasteboard', 'watch', 'release', 'activate', 'quit', 'interface', 'query', 'actions', 'intern', 'act', 'capture', 'screen', 'scale', 'diagnostics'], unexpected),
            launch: () => Stream.die(new Error('unexpected launch')),
            subscribe: () => Stream.fromQueue(pushes).pipe(Stream.mapEffect((event) => Effect.orDie(encodeEvent(event)))),
            dictionary: Effect.fnUntraced(function* ({ url, instance, prompting }) {
                yield* Ref.update(handed, Array.append({ dictionary: url.href, instance, prompting }));
                const { watched } = yield* Array.findFirst(hosts, (host) => host.watched.instance === instance && host.application.url.href === url.href).pipe(Effect.fromOption, Effect.orDie);
                return yield* Ref.modify(unread, (dictionaries) => [Array.head(dictionaries[watched.instance] ?? []), Record.map(dictionaries, (left, generation) => (generation === watched.instance ? Array.drop(left, 1) : left))]).pipe(Effect.flatMap(Option.getOrElse(unexpected)));
            }),
            execute: Effect.fnUntraced(function* ({ instance, command, arguments: { '----': source, ...eventArguments } }) {
                const { evaluate } = yield* Array.findFirst(hosts, ({ watched }) => watched.instance === instance).pipe(Effect.fromOption, Effect.orDie);
                yield* Ref.update(handed, Array.append({ execute: instance, command, eventArguments }));
                const text = yield* Effect.orDie(decodeText(source));
                const answered = yield* Effect.try({
                    try: () =>
                        evaluate(
                            text,
                            Option.map(
                                Array.findFirst(Record.values(eventArguments), (value) => decodeLanguage(value)),
                                Struct.get('name'),
                            ),
                        ),
                    catch: (cause) => AutomationError.classify(cause),
                });
                return { reply: yield* Effect.orDie(decodeReply(answered)), written: WRITTEN };
            }),
        });
        const client = AutomationClient.layerHandlers.pipe(Layer.provide(handlers));
        return HttpRouter.serve(Layer.effect(Mac, Mac.make(pushes, handed)), { disableLogger: true, disableListenLog: true }).pipe(
            Layer.provide([client, layerTest]),
            Layer.tap((services) => Context.get(services, Mac).link(INSTALLED.photoshop2027, { serves: 'scripts' })),
        );
    }).pipe(Layer.unwrap);
}

const typings = TypeScriptDeclarations.layerBundled(dirname(findPackageJSON('@rasm/atelier', import.meta.url) ?? ''));
const declarations = Server.layer({ name: 'atelier', version: '0.1.0', registrations: Declarations.layer }).pipe(Layer.provide([McpServer.McpServer.layer, AdobeInstallation.layer(), typings, layerAead, layerSecureRandom]));
const registry = temporaryFolder(
    Record.mapEntries(
        {
            PS: [
                { pluginId: 'app.suite.photoshop', status: 'enabled', hostMinVersion: '27.11.0' },
                { pluginId: 'app.suite.photoshop.retired', status: 'disabled', hostMinVersion: '25.0.0' },
                { pluginId: 'app.suites.photoshop', status: 'enabled', hostMinVersion: '25.0.0' },
                { pluginId: 'app.suite.photoshop.unversioned', status: 'enabled' },
            ],
            ID: [{ pluginId: 'app.suite.indesign', status: 'enabled', hostMinVersion: '22.0.0' }],
            aftereffects: [{ pluginId: 'app.suite.aftereffects', status: 'enabled', hostMinVersion: '27.0.0' }],
        },
        (plugins, app) => [`Library/Application Support/Adobe/UXP/PluginsInfo/v1/${app}.json`, Formatter.formatJson({ plugins })],
    ),
);
const machine = Layer.effect(
    UxpPackage.Machine,
    Effect.map(registry, (home) => ({ platform: 'darwin' as const, home })),
);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(Layer.merge(declarations, machine).pipe(Layer.provideMerge(layer)), { excludeTestServices: true })('makeScriptRunner', (shared) =>
    shared.layer(Mac.layer, { buildPerTest: true })((suite) => {
        suite.effect.each([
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
            { state: 'a plug-in installed for a newer version', target: INSTALLED.photoshop2026, body: 'return app.activeDocument.name;', answer: { result: Option.some('poster.psd'), written: WRITTEN }, handed: [discovery(INSTALLED.photoshop2026, true), execution(INSTALLED.photoshop2026, 'miscDjxM')] },
            {
                state: 'no plug-in and a language parameter',
                target: INSTALLED.inDesign2026,
                body: "return require('indesign').app.activeDocument.name;",
                answer: { result: Option.some('menu.indd'), written: WRITTEN },
                handed: [discovery(INSTALLED.inDesign2026, true), execution(INSTALLED.inDesign2026, 'miscdosc', { lang: { _tag: 'enumerator', name: 'USLg' } })],
            },
            {
                state: 'a language parameter and a plug-in that has not linked',
                target: INSTALLED.inDesignBeta,
                body: "return require('indesign').app.activeDocument.name;",
                answer: { result: Option.some('menu.indd'), written: WRITTEN },
                handed: [discovery(INSTALLED.inDesignBeta, false), execution(INSTALLED.inDesignBeta, 'miscdosc', { lang: { _tag: 'enumerator', name: 'USLg' } })],
            },
            {
                state: 'another instance of the installation requiring its own language keyword',
                target: INSTALLED.inDesign2026Other,
                body: 'return app.activeDocument.name;',
                answer: { result: Option.some('menu.indd'), written: WRITTEN },
                handed: [discovery(INSTALLED.inDesign2026Other, true), execution(INSTALLED.inDesign2026Other, 'IDxxdosc', { lng2: { _tag: 'enumerator', name: 'JSLg' } })],
            },
            { state: 'an engine of its own', target: INSTALLED.illustratorBeta, body: 'return app.userInteractionLevel;', answer: { result: Option.some('DONTDISPLAYALERTS'), written: WRITTEN }, handed: [discovery(INSTALLED.illustratorBeta, true), execution(INSTALLED.illustratorBeta, 'miscDjxM')] },
            { state: 'the Acrobat compiler for a CARO event', target: INSTALLED.acrobat, body: "return [this.documentFileName, app.alert('Save?', 0, 2)];", answer: { result: Option.some(['form.pdf', 3]), written: WRITTEN }, handed: [discovery(INSTALLED.acrobat, true), execution(INSTALLED.acrobat, 'CAROdosc')] },
        ])(
            'runs a script in $target.application.name with $state',
            Effect.fnUntraced(function* ({ target, body, answer, handed }) {
                const { call, run, link } = yield* Mac;
                assert.deepStrictEqual(yield* call(run(target, body), link(target, { serves: 'scripts' })), { answer: Result.succeed(answer), handed });
            }),
        );

        suite.effect.each([
            { reason: 'no dictionary', target: INSTALLED.premierePro2026, body: 'return 7;', message: 'scripting dictionary undeclared', handed: [discovery(INSTALLED.premierePro2026, true)] },
            { reason: 'no script command', target: INSTALLED.mediaEncoder2026, body: 'return 7;', message: 'No linked plugin or script command in the dictionary of Adobe Media Encoder 2026, candidates: open', handed: [discovery(INSTALLED.mediaEncoder2026, true)] },
            { reason: 'an optional language that accepts only AppleScript', target: INSTALLED.inDesignAppleScript, body: 'return 7;', message: 'No linked plugin or script command in the dictionary of Adobe InDesign 2026, candidates: do script', handed: [discovery(INSTALLED.inDesignAppleScript, true)] },
            { reason: 'an exit before its plug-in links', target: INSTALLED.afterEffectsBeta, body: 'return 7;', message: 'linked plugin of Adobe After Effects (Beta): unavailable', handed: [{ early: { application: 'Adobe After Effects (Beta)', route: 'Unlinked' } }] },
            {
                reason: 'a malformed reply after observed writes',
                target: INSTALLED.afterEffects2026,
                body: 'return 7;',
                message: 'reply to Run return 7;: refused',
                handed: [discovery(INSTALLED.afterEffects2026, true), execution(INSTALLED.afterEffects2026, 'miscDjxM'), { text: Formatter.formatJson({ written: ['file:///Users/artist/menu.pdf'] }) }],
            },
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

        suite.effect(
            'refuses the old connection after a plug-in of the same key replaces it',
            Effect.fnUntraced(function* () {
                const { link, owner } = yield* Mac;
                const target = INSTALLED.photoshopBeta;
                const before = yield* link(target, { serves: 'scripts' });
                const after = yield* link(target, { serves: 'scripts' });
                const { instance } = target.watched;
                const superseded = yield* Effect.result(owner(before.identity, instance));
                assertTrue(Result.isFailure(superseded) && AutomationError.hasReason('undelivered')(superseded.failure));
                assert.strictEqual((yield* owner(after.identity, instance)).instance, instance);
            }),
        );

        suite.effect(
            'ends the link wait when the arriving plug-in serves no scripts',
            Effect.fnUntraced(function* () {
                const { call, run, link } = yield* Mac;
                const target = INSTALLED.photoshopBeta;
                const { answer, handed } = yield* call(run(target, 'return 7;'), link(target, { serves: 'pictures' }));
                assert.deepStrictEqual([Result.mapError(answer, Struct.get('message')), handed], [Result.fail('linked plugin of Adobe Photoshop (Beta): unavailable'), [{ early: { application: target.application.name, route: 'Unlinked' } }]]);
            }),
        );

        suite.effect(
            'reports an undelivered script when the deadline expires waiting for its plug-in',
            Effect.fnUntraced(function* () {
                const { call, run } = yield* Mac;
                const clock = yield* TestClock.make();
                const target = INSTALLED.afterEffects2027;
                const script = Effect.provideService(run(target, 'return 7;', Duration.seconds(1)), Clock.Clock, clock);
                const { answer, handed } = yield* call(script, clock.adjust('1 second'));
                assert.deepStrictEqual([Result.mapError(answer, AutomationError.hasReason('undelivered')), handed], [Result.fail(true), [{ early: { application: target.application.name, route: 'Unlinked' } }]]);
            }),
        );

        suite.effect(
            'preserves uncertain delivery when the plug-in receives the script but never replies',
            Effect.fnUntraced(function* () {
                const { call, run, link } = yield* Mac;
                const clock = yield* TestClock.make();
                const target = INSTALLED.afterEffects2027;
                yield* link(target, { id: 'app.suite.aftereffects', serves: 'scripts', received: Effect.andThen(clock.adjust('1 second'), Effect.never) });
                const script = Effect.provideService(run(target, 'return 7;', Duration.seconds(1)), Clock.Clock, clock);
                const { answer, handed } = yield* call(script, Effect.void);
                assert.deepStrictEqual([Result.mapError(answer, AutomationError.hasReason('unansweredMayHaveRun')), handed], [Result.fail(true), [{ plugin: target.application.name, label: 'Run return 7;' }]]);
            }),
        );

        suite.effect(
            'reads the selected process again after refusal and uses its latest advertised command',
            Effect.fnUntraced(function* () {
                const { call, run } = yield* Mac;
                const target = INSTALLED.illustrator2026;
                const answers = yield* Effect.forEach(['return 7;', 'return 8;', 'return 9;'], (body) => Effect.map(call(run(target, body), Effect.void), ({ answer, handed }) => ({ answer: Result.mapBoth(answer, { onSuccess: Struct.get('result'), onFailure: Struct.get('message') }), handed })));
                assert.deepStrictEqual(answers, [
                    { answer: Result.fail('dictionary request unanswered'), handed: [discovery(target, true)] },
                    { answer: Result.succeed(Option.some(8)), handed: [discovery(target, true), execution(target, 'miscDjxM')] },
                    { answer: Result.succeed(Option.some(9)), handed: [discovery(target, true), execution(target, 'testDjxM')] },
                ]);
            }),
        );

        suite.effect.each([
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

        suite.effect(
            'refuses to draw an object at once where the plug-in linked draws none',
            Effect.fnUntraced(function* () {
                const { call, findDrawing } = yield* Mac;
                const target = INSTALLED.photoshop2027;
                const { answer, handed } = yield* call(findDrawing(target), Effect.void);
                assert.deepStrictEqual([Result.mapError(answer, Struct.get('message')), handed], [Result.fail(`No linked plugin for Adobe Photoshop 2027 process ${target.watched.instance} serving render`), []]);
            }),
        );
    }),
);
