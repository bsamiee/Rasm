import { run } from '@rasm/process/run';
import { Array, Cause, Duration, Effect, Option, Schema, Struct } from 'effect';
import { Chrome } from '#/manifest';

// --- [TYPES] ---------------------------------------------------------------------------

interface Control {
    readonly id: string;
    readonly role: string;
    readonly name?: string;
    readonly value?: string | number;
    readonly url?: string;
    readonly checked?: boolean;
    readonly required?: boolean;
    readonly modal?: boolean;
    readonly children?: readonly Control[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEVCONSOLE = new URLPattern({ pathname: '/webstore/devconsole/:publisher{/:item([a-p]{32})}?{/edit/:tab}?' });
const LOAD = ['--timeout', `${Duration.toMillis(Duration.minutes(1))}`] as const;
const MODAL = '[aria-modal=true]';
const EXPANDED = '[role=combobox][aria-expanded=true]';

// --- [MODELS] --------------------------------------------------------------------------

const Control: Schema.Codec<Control> = Schema.Struct({
    id: Schema.String,
    role: Schema.String,
    name: Schema.optionalKey(Schema.String),
    value: Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite])),
    url: Schema.optionalKey(Schema.String),
    checked: Schema.optionalKey(Schema.Boolean),
    required: Schema.optionalKey(Schema.Boolean),
    modal: Schema.optionalKey(Schema.Boolean),
    children: Schema.suspend((): Schema.Codec<Control> => Control).pipe(Schema.Array, Schema.optionalKey),
});

const Answer = Schema.fromJsonString(
    Schema.Struct({
        extensions: Schema.Struct({ id: Schema.String, path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        pages: Schema.Struct({ id: Schema.Int, url: Schema.String, selected: Schema.Boolean }).pipe(Schema.Array, Schema.optionalKey),
        extensionPages: Schema.Struct({ id: Schema.Int, url: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        snapshot: Schema.optionalKey(Control),
    }),
);

const Header = Schema.TemplateLiteralParser(['Status: ', Schema.String]);
const Want = Schema.Struct({ kind: Schema.Literals(['said', 'present', 'absent', 'item']), value: Schema.String });
const Settling = Schema.Tuple([Want, Schema.String]).pipe(Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const alarms = () =>
    [...document.querySelectorAll('[role=alert], [aria-live=assertive], [role=dialog] h4')]
        .filter((node) => node.checkVisibility())
        .map((node) => node.textContent.trim())
        .filter((text) => text.length > 0);

const settle = (raised: typeof alarms, want: typeof Want.Type, key: string) => {
    const { promise, resolve, reject } = Promise.withResolvers<void>();
    const before = raised();
    const showing = () => new Set([...document.querySelectorAll('[role=status], [aria-live]')].filter((node) => node.textContent.trim() === want.value));
    const stale = showing();
    const shows = {
        said: () => {
            const shown = showing();
            stale.forEach((node) => {
                if (!shown.has(node)) {
                    stale.delete(node);
                }
            });
            return [...shown].some((node) => !stale.has(node));
        },
        present: () => document.querySelector(want.value) !== null,
        absent: () => document.querySelector(want.value) === null,
        item: () => new URLPattern({ pathname: want.value }).exec(location.href)?.pathname.groups['item'] !== undefined,
    };
    const check = (observer: MutationObserver) => {
        const alarm = raised().find((text) => !before.includes(text));
        if (shows[want.kind]()) {
            observer.disconnect();
            resolve();
        } else if (alarm !== undefined) {
            observer.disconnect();
            reject(new Error(alarm));
        }
    };
    const observer = new MutationObserver((_, self) => {
        check(self);
    });
    observer.observe(document.documentElement, { subtree: true, childList: true, characterData: true, attributes: true });
    check(observer);
    Reflect.set(globalThis, Symbol.for(key), promise);
};

const call = (...words: readonly [string, ...string[]]) =>
    Effect.flatMap(run(['chrome-devtools', ...words, '--output-format', 'json']), ({ stdout }) => Effect.mapError(Schema.decodeEffect(Answer)(stdout), (cause) => new Cause.UnknownError(cause, `chrome-devtools ${words.join(' ')} prints an answer the Answer schema refuses`)));

const connect = Effect.flatMap(run(['chrome-devtools', 'status']), ({ stdout }) => (stdout.includes('--auto-connect') ? Effect.void : Effect.asVoid(run(['chrome-devtools', 'start', '--autoConnect', '--categoryExtensions', '--experimentalIncludeAllPages', '--experimentalDevtools', '--workspace=/']))));

const flatten = (control: Control): Array.NonEmptyReadonlyArray<Control> => [control, ...(control.children ?? []).flatMap(flatten)];

const read = (page: string) =>
    Effect.flatMap(call('take_snapshot', page), ({ snapshot }) =>
        Effect.fromNullishOr(snapshot).pipe(
            Effect.mapBoth({
                onSuccess: flatten,
                onFailure: () => new Cause.NoSuchElementError(`chrome-devtools take_snapshot ${page} prints no snapshot`),
            }),
        ),
    );

const named = (page: string, role: string, name: string) =>
    Effect.flatMap(read(page), (controls) =>
        Effect.fromOption(
            Array.findFirst(controls, (control) => control.role === role && control.name === name),
            () => new Cause.NoSuchElementError(`${Chrome.DASHBOARD} shows no ${role} "${name}"`),
        ),
    );

const act = Effect.fnUntraced(function* (page: string, want: typeof Want.Type, trigger: ReturnType<typeof call>) {
    const settling = yield* Schema.encodeEffect(Settling)([want, settle.name]);
    yield* call('evaluate_script', `() => (${settle.toString()})(${alarms.toString()}, ...${settling})`, '--pageId', page, '--waitForStableDom', 'false');
    yield* trigger;
    return yield* call('evaluate_script', `() => ((_, key) => Reflect.get(globalThis, Symbol.for(key)))(...${settling})`, '--pageId', page, '--waitForStableDom', 'false');
});

const press = (page: string, role: string, name: string, want?: typeof Want.Type) => Effect.flatMap(named(page, role, name), ({ id }) => (want === undefined ? call('click', page, id) : act(page, want, call('click', page, id))));

const fill = (page: string, name: string, value: string) => Effect.flatMap(named(page, 'textbox', name), ({ id }) => call('fill', page, id, value));

const choose = (page: string, name: string, value: string) => Effect.andThen(press(page, 'combobox', name, { kind: 'present', value: EXPANDED }), press(page, 'option', value, { kind: 'absent', value: EXPANDED }));

const shownItem = (page: string) =>
    Effect.flatMap(read(page), (controls) =>
        Effect.fromOption(
            Option.flatMapNullishOr(Option.fromNullishOr(Array.headNonEmpty(controls).url), (url) => DEVCONSOLE.exec(url)?.pathname.groups['item']),
            () => new Cause.NoSuchElementError(`${Chrome.DASHBOARD} shows no item page`),
        ),
    );

const itemStatus = (controls: readonly Control[]) => Array.findFirst(controls, ({ name }) => Option.map(Schema.decodeUnknownOption(Header)(name), ([, state]) => state));

const openDashboard = Effect.acquireRelease(
    Effect.flatMap(call('new_page', Chrome.DASHBOARD, '--background', ...LOAD), ({ pages = [] }) => Effect.fromOption(Array.findFirst(pages, Struct.get('selected')), () => new Cause.NoSuchElementError(`chrome-devtools new_page ${Chrome.DASHBOARD} selects no page`))),
    ({ id }) => Effect.ignore(call('close_page', `${id}`)),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const DevTools = {
    DEVCONSOLE,
    LOAD,
    MODAL,
    call,
    connect,
    flatten,
    read,
    named,
    act,
    press,
    fill,
    choose,
    shownItem,
    itemStatus,
    openDashboard,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { DevTools };
