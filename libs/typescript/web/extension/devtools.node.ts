import { runProcess } from '@rasm/process/run';
import { Array, Data, Duration, Effect, Formatter, Option, Schema, Struct } from 'effect';
import { ExtensionError } from '#/errors';
import { ExtensionManifest } from '#/manifest';
import { PageCondition } from '#/page-condition';

// --- [VALUES] --------------------------------------------------------------------------

const EXPANDED_COMBOBOX = '[role=combobox][aria-expanded=true]';
const NAVIGATION_TIMEOUT = ['--timeout', `${Duration.toMillis(Duration.minutes(1))}`] as const;
const RELOAD_ON_CLOSE = "() => addEventListener('pagehide', () => chrome.runtime.reload())";

const INSTALL = [
    `ask() { said=$(chrome-devtools "$@") || { printf '%s\\n' "$said" >&2; exit 1; }; }`,
    'ask install_extension "$1"',
    `ask new_page "chrome-extension://\${said##*Id: }/${ExtensionManifest.file}" --background`,
    `page=$(printf '%s\\n' "$said" | sed -n 's/^\\([0-9]*\\): chrome-extension:.* \\[selected\\]$/\\1/p')`,
    `ask evaluate_script "${RELOAD_ON_CLOSE}" --pageId "$page" --waitForStableDom false`,
    'ask close_page "$page"',
].join('; ');

// --- [TYPES] ---------------------------------------------------------------------------

class AccessibilityNode extends Schema.Opaque<AccessibilityNode>()(
    Schema.Struct({
        id: Schema.String,
        role: Schema.String,
        name: Schema.optionalKey(Schema.String),
        value: Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite])),
        url: Schema.optionalKey(Schema.String),
        checked: Schema.optionalKey(Schema.Boolean),
        required: Schema.optionalKey(Schema.Boolean),
        modal: Schema.optionalKey(Schema.Boolean),
        children: Schema.suspend((): Schema.Codec<AccessibilityNode> => AccessibilityNode).pipe(Schema.Array, Schema.optionalKey),
    }),
) {}

const Pages = Schema.Struct({ id: Schema.Int, url: Schema.String, selected: Schema.Boolean }).pipe(Schema.Array, Schema.optionalKey);

class DevTools extends Data.Class<{ readonly id: number; readonly url: string }> {
    static readonly daemon = { status: ['chrome-devtools', 'status'], autoConnectFlag: '--auto-connect', start: ['chrome-devtools', 'start', '--autoConnect', '--categoryExtensions', '--experimentalIncludeAllPages', '--experimentalDevtools', '--workspace=/'] } as const;

    static readonly invoke = Effect.fnUntraced(function* (...argv: readonly [string, ...string[]]) {
        const { stdout } = yield* runProcess(['chrome-devtools', ...argv, '--output-format', 'json']);
        return yield* Effect.mapError(decodeOutput(stdout), ExtensionError.from({ _tag: 'Undecodable' }, `chrome-devtools ${argv.join(' ')}`));
    });

    static readonly connect = Effect.flatMap(runProcess(DevTools.daemon.status), ({ stdout }) => (stdout.includes(DevTools.daemon.autoConnectFlag) ? Effect.void : runProcess(DevTools.daemon.start)));

    static readonly flatten = (node: AccessibilityNode): Array.NonEmptyReadonlyArray<AccessibilityNode> => [node, ...(node.children ?? []).flatMap(DevTools.flatten)];

    static readonly open = (url: string) =>
        Effect.acquireRelease(
            Effect.flatMap(DevTools.invoke('new_page', url, '--background', ...NAVIGATION_TIMEOUT), ({ pages = [], extensionPages = [] }) =>
                Effect.fromOption(
                    Option.map(Array.findFirst([...pages, ...extensionPages], Struct.get('selected')), (page) => new DevTools(Struct.pick(page, ['id', 'url']))),
                    () => ExtensionError.of({ _tag: 'Missing', expected: 'a selected page' }, `chrome-devtools new_page ${url}`),
                ),
            ),
            ({ id }) => Effect.ignore(DevTools.invoke('close_page', `${id}`)),
        );

    static readonly install = Effect.fnUntraced(function* (folder: string) {
        const { message = '' } = yield* DevTools.invoke('install_extension', folder);
        const id = yield* Effect.fromOption(
            Option.map(decodeInstalled(message), ([, extensionId]) => extensionId),
            () => ExtensionError.of({ _tag: 'Missing', expected: 'an extension ID' }, `chrome-devtools install_extension ${folder}`),
        );
        const page = yield* DevTools.open(new URL(ExtensionManifest.file, `chrome-extension://${id}`).href);
        yield* DevTools.invoke('evaluate_script', RELOAD_ON_CLOSE, '--pageId', `${page.id}`, '--waitForStableDom', 'false');
        return id;
    }, Effect.scoped);

    static readonly installCommand = (folder: string) => ['sh', '-c', INSTALL, 'sh', folder] as const;

    get snapshot() {
        return Effect.flatMap(DevTools.invoke('take_snapshot', `${this.id}`), ({ snapshot }) => Effect.fromOption(Option.map(Option.fromNullishOr(snapshot), DevTools.flatten), () => ExtensionError.of({ _tag: 'Missing', expected: 'a snapshot' }, `chrome-devtools take_snapshot ${this.id}`)));
    }

    navigate(url: string) {
        return Effect.andThen(DevTools.invoke('navigate_page', `${this.id}`, '--url', url, ...NAVIGATION_TIMEOUT), this.snapshot);
    }

    find<A>(select: (nodes: Array.NonEmptyReadonlyArray<AccessibilityNode>) => Option.Option<A>, expected: string) {
        return Effect.flatMap(this.snapshot, (nodes) => Effect.fromOption(select(nodes), () => ExtensionError.of({ _tag: 'Missing', expected }, this.url)));
    }

    waitFor<A, E, R>(condition: PageCondition, trigger: Effect.Effect<A, E, R>) {
        const evaluate = (source: string) => DevTools.invoke('evaluate_script', source, '--pageId', `${this.id}`, '--waitForStableDom', 'false');
        return evaluate(`() => (${PageCondition.observe.toString()})(${Formatter.formatJson(condition)})`).pipe(Effect.andThen(trigger), Effect.andThen(evaluate(PageCondition.result.toString())));
    }

    click(role: string, name: string, condition?: PageCondition) {
        return Effect.flatMap(this.#getByRole(role, name), ({ id }) => {
            const click = DevTools.invoke('click', `${this.id}`, id);
            return condition === undefined ? click : this.waitFor(condition, click);
        });
    }

    fill(name: string, value: string) {
        return Effect.flatMap(this.#getByRole('textbox', name), ({ id }) => DevTools.invoke('fill', `${this.id}`, id, value));
    }

    choose(name: string, value: string) {
        return Effect.andThen(this.click('combobox', name, { _tag: 'Attached', value: EXPANDED_COMBOBOX }), this.click('option', value, { _tag: 'Detached', value: EXPANDED_COMBOBOX }));
    }

    upload(isTarget: (name: string) => boolean, file: string, condition: PageCondition) {
        return this.find(
            Array.findFirst(({ role, name = '' }: AccessibilityNode) => role === 'button' && isTarget(name)),
            `a button to upload ${file} to`,
        ).pipe(Effect.flatMap(({ id }) => this.waitFor(condition, DevTools.invoke('upload_file', `${this.id}`, id, file))));
    }

    #getByRole(role: string, name: string) {
        return this.find(
            Array.findFirst((node: AccessibilityNode) => node.role === role && node.name === name),
            `${role} "${name}"`,
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeInstalled = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['Extension installed. Id: ', Schema.String]));
const decodeOutput = Schema.decodeEffect(Schema.fromJsonString(Schema.Struct({ message: Schema.optionalKey(Schema.String), pages: Pages, extensionPages: Pages, snapshot: Schema.optionalKey(AccessibilityNode) })));

// --- [EXPORTS] -------------------------------------------------------------------------

export { DevTools };
