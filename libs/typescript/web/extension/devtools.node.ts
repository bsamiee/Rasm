import { run } from '@rasm/process/child/run';
import { Array, Cause, Data, Duration, Effect, Formatter, Option, Schema, String, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { type DevToolsWant, observeDevTools, readDevTools } from '#/devtools';
import { ExtensionError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const LOAD = ['--timeout', `${Duration.toMillis(Duration.minutes(1))}`] as const;

// --- [TYPES] ---------------------------------------------------------------------------

class DevToolsControl extends Schema.Opaque<DevToolsControl>()(
    Schema.Struct({
        id: Schema.String,
        role: Schema.String,
        name: Schema.optionalKey(Schema.String),
        value: Schema.optionalKey(Schema.Union([Schema.String, Schema.Finite])),
        url: Schema.optionalKey(Schema.String),
        checked: Schema.optionalKey(Schema.Boolean),
        required: Schema.optionalKey(Schema.Boolean),
        modal: Schema.optionalKey(Schema.Boolean),
        children: Schema.suspend((): Schema.Codec<DevToolsControl> => DevToolsControl).pipe(Schema.Array, Schema.optionalKey),
    }),
) {}

class DevTools extends Data.Class<{ readonly id: number; readonly url: string }> {
    static readonly pattern = new URLPattern({ pathname: '/webstore/devconsole/:publisher{/:item([a-p]{32})}?{/edit/:tab}?' });
    static readonly modal = '[aria-modal=true]';
    static readonly session = { status: ['chrome-devtools', 'status'], connected: '--auto-connect', start: ['chrome-devtools', 'start', '--autoConnect', '--categoryExtensions', '--experimentalIncludeAllPages', '--experimentalDevtools', '--workspace=/'] } as const;
    static readonly words = (...words: readonly [string, ...string[]]) => ['chrome-devtools', ...words, '--output-format', 'json'] as const;
    static readonly invoke = (...words: readonly [string, ...string[]]) => Effect.flatMap(run(DevTools.words(...words)), ({ stdout }) => decodeAnswer(stdout).pipe(Effect.mapError(ExtensionError.from({ _tag: 'Undecodable' }, ['chrome-devtools', ...words].join(' ')))));
    static readonly connect = Effect.flatMap(run(DevTools.session.status), ({ stdout }) => (stdout.includes(DevTools.session.connected) ? Effect.void : run(DevTools.session.start)));
    static readonly flatten = (control: DevToolsControl): Array.NonEmptyReadonlyArray<DevToolsControl> => [control, ...(control.children ?? []).flatMap(DevTools.flatten)];
    static readonly #header = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['Status: ', Schema.String]));
    static readonly status = (controls: readonly DevToolsControl[]) => Array.findFirst(controls, ({ name }) => Option.map(DevTools.#header(name), ([, state]) => state));
    static readonly image = ({ id, url }: DevToolsControl) =>
        Effect.fromOption(Option.fromNullishOr(url), () => new Cause.NoSuchElementError(`image ${id} states no URL`)).pipe(Effect.map(String.replace(/[=][\w\-]+$/v, '=s0')), Effect.flatMap(HttpClient.get), Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.flatMap(Struct.get('arrayBuffer')));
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

    get read() {
        return Effect.flatMap(DevTools.invoke('take_snapshot', `${this.id}`), ({ snapshot }) => Effect.fromOption(Option.map(Option.fromNullishOr(snapshot), DevTools.flatten), () => new Cause.NoSuchElementError(`chrome-devtools take_snapshot ${this.id} prints no snapshot`)));
    }

    get item() {
        return this.#find((controls) => Option.flatMapNullishOr(Option.fromNullishOr(Array.headNonEmpty(controls).url), (url) => DevTools.pattern.exec(url)?.pathname.groups['item']), 'shows no item page');
    }

    navigate(url: string) {
        return Effect.andThen(DevTools.invoke('navigate_page', `${this.id}`, '--url', url, ...LOAD), this.read);
    }

    named(role: string, name: string) {
        return this.#find(
            Array.findFirst((control: DevToolsControl) => control.role === role && control.name === name),
            `shows no ${role} "${name}"`,
        );
    }

    act<A, E, R>(want: DevToolsWant, trigger: Effect.Effect<A, E, R>) {
        return Effect.flatMap(
            SecureRandom.SecureRandom.use((random) => random.uuidV4()),
            (key) => {
                const evaluate = <Args extends readonly unknown[]>(body: (...args: Args) => unknown, ...args: Args) => DevTools.invoke('evaluate_script', `() => (${body.toString()})(...${Formatter.formatJson(args)})`, '--pageId', `${this.id}`, '--waitForStableDom', 'false');
                return evaluate(observeDevTools, key, want).pipe(Effect.andThen(trigger), Effect.andThen(evaluate(readDevTools, key)));
            },
        );
    }

    press(role: string, name: string, want?: DevToolsWant) {
        return Effect.flatMap(this.named(role, name), ({ id }) => {
            const click = DevTools.invoke('click', `${this.id}`, id);
            return want === undefined ? click : this.act(want, click);
        });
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
        return this.#find(
            Array.findFirst(({ role, name = '' }: DevToolsControl) => role === 'button' && name.startsWith(drop) && name.endsWith('Drop image here')),
            `offers no ${drop} drop target`,
        ).pipe(Effect.flatMap(({ id }) => this.act({ _tag: 'Present', value: `img[alt=${Formatter.formatJson(alt)}]` }, DevTools.invoke('upload_file', `${this.id}`, id, file))));
    }

    #find<A>(select: (controls: Array.NonEmptyReadonlyArray<DevToolsControl>) => Option.Option<A>, missing: string) {
        return Effect.flatMap(this.read, (controls) => Effect.fromOption(select(controls), () => new Cause.NoSuchElementError(`${this.url} ${missing}`)));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeAnswer = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            extensions: Schema.Struct({ id: Schema.String, path: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
            pages: Schema.Struct({ id: Schema.Int, url: Schema.String, selected: Schema.Boolean }).pipe(Schema.Array, Schema.optionalKey),
            extensionPages: Schema.Struct({ id: Schema.Int, url: Schema.String }).pipe(Schema.Array, Schema.optionalKey),
            snapshot: Schema.optionalKey(DevToolsControl),
        }),
    ),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { DevTools, DevToolsControl };
