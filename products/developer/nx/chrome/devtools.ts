import { run } from '@rasm/process/run';
import { Array, Cause, Data, Duration, Effect, Formatter, Option, Schema, String, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { ChromeError } from '#/errors';

// --- [TYPES] ---------------------------------------------------------------------------

type Want = Data.TaggedEnum<{ Said: { readonly value: string }; Present: { readonly value: string }; Absent: { readonly value: string }; Item: { readonly value: string } }>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const LOAD = ['--timeout', `${Duration.toMillis(Duration.minutes(1))}`] as const;

// --- [MODELS] --------------------------------------------------------------------------

class Control extends Schema.Opaque<Control>()(
    Schema.Struct({
        id: Schema.String,
        role: Schema.String,
        name: Schema.optionalKey(Schema.String),
        value: Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite])),
        url: Schema.optionalKey(Schema.String),
        checked: Schema.optionalKey(Schema.Boolean),
        required: Schema.optionalKey(Schema.Boolean),
        modal: Schema.optionalKey(Schema.Boolean),
        children: Schema.suspend((): Schema.Codec<Control> => Control).pipe(Schema.Array, Schema.optionalKey),
    }),
) {}

const Answer = Schema.fromJsonString(
    Schema.Struct({
        extensions: Schema.Struct({ id: Schema.String, path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        pages: Schema.Struct({ id: Schema.Int, url: Schema.String, selected: Schema.Boolean }).pipe(Schema.Array, Schema.optionalKey),
        extensionPages: Schema.Struct({ id: Schema.Int, url: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
        snapshot: Schema.optionalKey(Control),
    }),
);

// --- [SERVICES] ------------------------------------------------------------------------

class DevTools extends Data.Class<{ readonly id: number; readonly url: string }> {
    static readonly pattern = new URLPattern({ pathname: '/webstore/devconsole/:publisher{/:item([a-p]{32})}?{/edit/:tab}?' });
    static readonly modal = '[aria-modal=true]';
    static readonly invoke = (...words: readonly [string, ...string[]]) => Effect.flatMap(run(['chrome-devtools', ...words, '--output-format', 'json']), ({ stdout }) => Schema.decodeEffect(Answer)(stdout).pipe(Effect.mapError(ChromeError.of({ _tag: 'Undecodable' }, `chrome-devtools ${words.join(' ')}`))));
    static readonly connect = Effect.flatMap(run(['chrome-devtools', 'status']), ({ stdout }) => Effect.when(run(['chrome-devtools', 'start', '--autoConnect', '--categoryExtensions', '--experimentalIncludeAllPages', '--experimentalDevtools', '--workspace=/']), Effect.succeed(!stdout.includes('--auto-connect'))));
    static readonly flatten = (control: Control): Array.NonEmptyReadonlyArray<Control> => [control, ...(control.children ?? []).flatMap(DevTools.flatten)];
    static readonly #header = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['Status: ', Schema.String]));
    static readonly status = (controls: readonly Control[]) => Array.findFirst(controls, ({ name }) => Option.map(DevTools.#header(name), ([, state]) => state));
    static readonly image = ({ id, url }: Control) =>
        Effect.fromOption(Option.fromNullishOr(url), () => new Cause.NoSuchElementError(`image ${id} states no URL`)).pipe(Effect.map(String.replace(/[=][\w-]+$/u, '=s0')), Effect.flatMap(HttpClient.get), Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.flatMap(Struct.get('arrayBuffer')));
    static readonly open = (url: string) =>
        Effect.acquireRelease(
            Effect.flatMap(DevTools.invoke('new_page', url, '--background', ...LOAD), ({ pages = [] }) =>
                Effect.fromOption(
                    Option.map(Array.findFirst(pages, Struct.get('selected')), (page) => new DevTools(Struct.pick(page, ['id', 'url']))),
                    () => new Cause.NoSuchElementError(`chrome-devtools new_page ${url} selects no page`),
                ),
            ),
            ({ id }) => Effect.ignore(DevTools.invoke('close_page', `${id}`)),
        );
    static readonly #settle = (want: Want, key: string, alarm: string) => {
        const { promise, resolve, reject } = Promise.withResolvers<void>();
        const raised = () =>
            [...document.querySelectorAll(alarm)]
                .filter((node) => node.checkVisibility())
                .map((node) => node.textContent.trim())
                .filter((text) => text.length > 0);
        const before = new Set(raised());
        const showing = () => new Set([...document.querySelectorAll('[role=status], [aria-live]')].filter((node) => node.textContent.trim() === want.value));
        const held = { stale: showing() };
        const shows = {
            Said: () => {
                const shown = showing();
                held.stale = held.stale.intersection(shown);
                return shown.size > held.stale.size;
            },
            Present: () => document.querySelector(want.value) !== null,
            Absent: () => document.querySelector(want.value) === null,
            Item: () => new URLPattern({ pathname: want.value }).exec(location.href)?.pathname.groups['item'] !== undefined,
        };
        const check = (observer: MutationObserver) => {
            const alarmed = raised().find((text) => !before.has(text));
            [
                { settled: shows[want._tag](), settle: () => resolve() },
                { settled: alarmed !== undefined, settle: () => reject(new Error(alarmed)) },
            ]
                .filter(({ settled }) => settled)
                .slice(0, 1)
                .forEach(({ settle }) => {
                    observer.disconnect();
                    settle();
                });
        };
        const observer = new MutationObserver((_, self) => {
            check(self);
        });
        observer.observe(document.documentElement, { subtree: true, childList: true, characterData: true, attributes: true });
        check(observer);
        Reflect.set(globalThis, key, promise);
    };

    get read() {
        return Effect.flatMap(DevTools.invoke('take_snapshot', `${this.id}`), ({ snapshot }) => Effect.fromOption(Option.map(Option.fromNullishOr(snapshot), DevTools.flatten), () => new Cause.NoSuchElementError(`chrome-devtools take_snapshot ${this.id} prints no snapshot`)));
    }

    get item() {
        return Effect.flatMap(this.read, (controls) =>
            Effect.fromOption(
                Option.flatMapNullishOr(Option.fromNullishOr(Array.headNonEmpty(controls).url), (url) => DevTools.pattern.exec(url)?.pathname.groups['item']),
                () => new Cause.NoSuchElementError(`${this.url} shows no item page`),
            ),
        );
    }

    navigate(url: string) {
        return Effect.andThen(DevTools.invoke('navigate_page', `${this.id}`, '--url', url, ...LOAD), this.read);
    }

    named(role: string, name: string) {
        return Effect.flatMap(this.read, (controls) =>
            Effect.fromOption(
                Array.findFirst(controls, (control) => control.role === role && control.name === name),
                () => new Cause.NoSuchElementError(`${this.url} shows no ${role} "${name}"`),
            ),
        );
    }

    act<A, E, R>(want: Want, trigger: Effect.Effect<A, E, R>) {
        const settling = Formatter.formatJson([want, 'rasm:chrome:devtools:settle', '[role=alert], [aria-live=assertive], [role=dialog] h4']);
        return DevTools.invoke('evaluate_script', `() => (${DevTools.#settle.toString()})(...${settling})`, '--pageId', `${this.id}`, '--waitForStableDom', 'false').pipe(
            Effect.andThen(trigger),
            Effect.andThen(DevTools.invoke('evaluate_script', `() => ((_, key) => Reflect.get(globalThis, key))(...${settling})`, '--pageId', `${this.id}`, '--waitForStableDom', 'false')),
        );
    }

    press(role: string, name: string, want?: Want) {
        return Effect.flatMap(this.named(role, name), ({ id }) => Option.match(Option.fromUndefinedOr(want), { onNone: () => DevTools.invoke('click', `${this.id}`, id), onSome: (settled) => this.act(settled, DevTools.invoke('click', `${this.id}`, id)) }));
    }

    fill(name: string, value: string) {
        return Effect.flatMap(this.named('textbox', name), ({ id }) => DevTools.invoke('fill', `${this.id}`, id, value));
    }

    choose(name: string, value: string) {
        return Effect.andThen(this.press('combobox', name, { _tag: 'Present', value: '[role=combobox][aria-expanded=true]' }), this.press('option', value, { _tag: 'Absent', value: '[role=combobox][aria-expanded=true]' }));
    }

    remove(alt: string) {
        return Effect.andThen(this.press('button', `Remove image ${alt}`, { _tag: 'Present', value: DevTools.modal }), this.press('button', 'Remove', { _tag: 'Absent', value: `img[alt=${Formatter.formatJson(alt)}]` }));
    }

    upload(drop: string, file: string, alt: string) {
        return Effect.flatMap(this.read, (controls) =>
            Effect.fromOption(
                Array.findFirst(controls, ({ role, name = '' }) => role === 'button' && name.startsWith(drop) && name.endsWith('Drop image here')),
                () => new Cause.NoSuchElementError(`${this.url} offers no ${drop} drop target`),
            ),
        ).pipe(Effect.flatMap(({ id }) => this.act({ _tag: 'Present', value: `img[alt=${Formatter.formatJson(alt)}]` }, DevTools.invoke('upload_file', `${this.id}`, id, file))));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { DevTools };
