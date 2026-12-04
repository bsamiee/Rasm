import { join, posix } from 'node:path';
import type { NodeServices } from '@effect/platform-node/NodeServices';
import { spawn } from '@rasm/nx/runtime';
import { Array, Cause, Config, Console, Duration, Effect, FileSystem, Glob, Match, Option, Predicate, Record, Result, Schedule, Schema, type Scope, Stream, String, Struct } from 'effect';
import { Zip } from 'effect/encoding';
import { HttpClient, type HttpClientError, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';
import sharp from 'sharp';

// --- [TYPES] ---------------------------------------------------------------------------

interface Control {
    readonly id: string;
    readonly role: string;
    readonly name?: string | null;
    readonly value?: string | number | null;
    readonly url?: string | null;
    readonly checked?: boolean | null;
    readonly required?: boolean | null;
    readonly children?: readonly Control[];
}

type Want = { readonly role: 'textbox'; readonly name: string; readonly value: string } | { readonly role: 'combobox'; readonly name: string; readonly value: string } | { readonly role: 'checkbox'; readonly name: string; readonly value: boolean };

interface Image {
    readonly slot: string;
    readonly drop: string;
    readonly file: string;
}

interface Change {
    readonly said: string;
    readonly apply: Effect.Effect<unknown, Error, NodeServices | HttpClient.HttpClient>;
}

interface Project {
    readonly root: string;
    readonly home: string;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DASHBOARD = 'https://chrome.google.com/webstore/devconsole';
const API = 'https://chromewebstore.googleapis.com';
const LOAD = ['--timeout', `${Duration.toMillis(Duration.minutes(1))}`] as const;
const SAVED = 'Item saved.';
const DELETED = 'Image deleted.';
const PUBLISHER = new URLPattern({ pathname: '/webstore/devconsole/:publisher' });
const ITEM = new URLPattern({ pathname: '/webstore/devconsole/:publisher/:item/edit/:tab' });

// --- [MODELS] --------------------------------------------------------------------------

const Data = Schema.Literals(['Personally identifiable information', 'Health information', 'Financial and payment information', 'Authentication information', 'Personal communications', 'Location', 'Web history', 'User activity', 'Website content']);
const Listing = Schema.Struct({ item: Schema.optionalKey(Schema.String), category: Schema.String, description: Schema.String, purpose: Schema.String, justifications: Schema.Record(Schema.String, Schema.String), data: Schema.Array(Data) });
const Stored = Schema.fromJsonString(Listing);
const Item = Schema.fromJsonString(Listing.mapFields(Struct.pick(['item'])));
const Manifest = Schema.fromJsonString(Schema.Struct({ permissions: Schema.String.pipe(Schema.Array, Schema.withDecodingDefaultKey(Effect.succeed([]))), icons: Schema.Struct({ '128': Schema.String }) }));
const Control: Schema.Codec<Control> = Schema.Struct({
    id: Schema.String,
    role: Schema.String,
    name: Schema.optionalKey(Schema.NullOr(Schema.String)),
    value: Schema.optionalKey(Schema.NullOr(Schema.Union([Schema.String, Schema.Number]))),
    url: Schema.optionalKey(Schema.NullOr(Schema.String)),
    checked: Schema.optionalKey(Schema.NullOr(Schema.Boolean)),
    required: Schema.optionalKey(Schema.NullOr(Schema.Boolean)),
    children: Schema.optionalKey(Schema.Array(Schema.suspend((): Schema.Codec<Control> => Control))),
});
const Snapshot = Schema.fromJsonString(Schema.Struct({ snapshot: Control }));
const Opened = Schema.fromJsonString(Schema.Struct({ pages: Schema.Array(Schema.Struct({ id: Schema.Int, url: Schema.String, selected: Schema.Boolean })) }));
const Answer = Schema.fromJsonString(Schema.Struct({ extensions: Schema.Struct({ id: Schema.String, path: Schema.String }).pipe(Schema.Array, Schema.optionalKey), extensionPages: Schema.Struct({ id: Schema.Int, url: Schema.String }).pipe(Schema.Array, Schema.optionalKey) }));
const Done = Schema.fromJsonString(Schema.Struct({}));
const Refused = Schema.fromJsonString(Schema.Array(Schema.Struct({ type: Schema.Literal('text'), text: Schema.String })));
const Said = Schema.fromJsonString(Schema.String);
const Outcome = Schema.TaggedUnion({ navigated: { url: Schema.String }, shown: {}, refused: { text: Schema.String } });
const Settled = Schema.fromJsonString(Outcome);
const Header = Schema.TemplateLiteralParser(['Status: ', Schema.String]);
const Revision = Schema.Struct({ state: Schema.String, distributionChannels: Schema.Array(Schema.Struct({ crxVersion: Schema.String })) }).pipe(Schema.optionalKey);
const Ended = Schema.Literals(['REJECTED', 'CANCELLED']);
const Flag = Schema.Boolean.pipe(Schema.withDecodingDefaultKey(Effect.succeed(false)));
const Status = Schema.Struct({ publishedItemRevisionStatus: Revision, submittedItemRevisionStatus: Revision, takenDown: Flag, warned: Flag, lastAsyncUploadState: Schema.optionalKey(Schema.String) });
const Upload = Schema.Struct({ uploadState: Schema.optionalKey(Schema.String) });
const Submitted = Schema.Struct({ state: Schema.String, warningInfo: Schema.Struct({ warnings: Schema.Array(Schema.Struct({ description: Schema.String })) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({ warnings: [] }))) });

// --- [SCRIPTS] -------------------------------------------------------------------------

const click = (element: HTMLElement) => {
    element.click();
};

const announced = (button: HTMLElement, done: string) =>
    new Promise<string>((resolve) => {
        const observer = new MutationObserver((records) => {
            const said = records
                .flatMap(({ target }) => Array.fromNullishOr((target instanceof Element ? target : target.parentElement)?.closest('[role=status], [role=alert], [aria-live=assertive]')))
                .map((region) => ({ text: region.textContent.trim(), alarm: region.matches('[role=alert], [aria-live=assertive]') }))
                .find(({ text, alarm }) => text === done || (alarm && text.length > 0));
            if (said !== undefined) {
                observer.disconnect();
                resolve(said.text);
            }
        });
        observer.observe(document.body, { subtree: true, childList: true, characterData: true });
        button.click();
    });

const shown = (alt: string) =>
    new Promise<typeof Outcome.Encoded>((resolve) => {
        const settle = (observer: MutationObserver) => {
            const image = [...document.images].some((each) => each.alt === alt);
            const alarm = [...document.querySelectorAll('[role=alert], [aria-live=assertive]')].map((region) => region.textContent.trim()).find((text) => text.length > 0);
            const outcome = image ? { _tag: 'shown' as const } : alarm === undefined ? undefined : { _tag: 'refused' as const, text: alarm };
            if (outcome !== undefined) {
                observer.disconnect();
                resolve(outcome);
            }
        };
        const observer = new MutationObserver(() => {
            settle(observer);
        });
        observer.observe(document.body, { subtree: true, childList: true, characterData: true });
        settle(observer);
    });

const created = () =>
    new Promise<typeof Outcome.Encoded>((resolve) => {
        const settle = () => {
            const dialog = document.querySelector<HTMLElement>('[role=dialog]');
            if (dialog?.querySelector('h4, [role=heading][aria-level="4"]') != null) {
                resolve({ _tag: 'refused', text: dialog.innerText.trim() });
            }
        };
        navigation.addEventListener('navigate', ({ destination }) => {
            resolve({ _tag: 'navigated', url: destination.url });
        });
        new MutationObserver(settle).observe(document.body, { subtree: true, childList: true });
        settle();
    });

const closed = (button: HTMLElement) =>
    new Promise<string>((resolve) => {
        const dialog = button.closest('[role=dialog]');
        const observer = new MutationObserver(() => {
            if (dialog?.isConnected !== true) {
                observer.disconnect();
                resolve(location.href);
            }
        });
        observer.observe(document.body, { subtree: true, childList: true });
        button.click();
    });

// --- [OPERATIONS] ----------------------------------------------------------------------

const devtools = <S extends Schema.Decoder<unknown>>(schema: S, words: Array.NonEmptyReadonlyArray<string>) =>
    Effect.flatMap(spawn(['chrome-devtools', ...words, '--output-format', 'json']), (answer) =>
        Option.match(Schema.decodeOption(Refused)(answer), {
            onSome: (said) => Effect.fail(new Cause.UnknownError(said, `chrome-devtools ${Array.headNonEmpty(words)}: ${said.map(Struct.get('text')).join('\n')}`)),
            onNone: () => Effect.mapError(Schema.decodeUnknownEffect(schema)(answer), (cause) => new Cause.UnknownError(cause, `chrome-devtools ${Array.headNonEmpty(words)} answers ${answer.trim()}`)),
        }),
    );

const connected = Effect.flatMap(spawn(['chrome-devtools', 'status']), (status) =>
    Effect.when(spawn(['chrome-devtools', 'start', '--autoConnect', '--categoryExtensions', '--experimentalIncludeAllPages', '--experimentalDevtools', '--workspace=/']), Effect.succeed(!status.includes('--auto-connect'))),
);

const evaluate = Effect.fnUntraced(
    function* <S extends Schema.Decoder<unknown>>(page: number, schema: S, script: (...values: never[]) => unknown, elements: readonly string[], values: readonly unknown[]) {
        const fs = yield* FileSystem.FileSystem;
        const file = yield* fs.makeTempFileScoped({ suffix: '.json' });
        const source = `(...elements) => (${script.toString()})(...elements, ...${JSON.stringify(values)})`;
        yield* devtools(Done, ['evaluate_script', source, '--pageId', `${page}`, ...(elements.length > 0 ? ['--args', ...elements] : []), '--waitForStableDom', 'false', '--filePath', file]);
        return yield* Effect.flatMap(fs.readFileString(file), Schema.decodeUnknownEffect(schema));
    },
    Effect.scoped,
);

const press = (page: number, id: string) => devtools(Done, ['evaluate_script', click.toString(), '--pageId', `${page}`, '--args', id, '--waitForStableDom', 'false']);

const flatten = (control: Control): readonly Control[] => [control, ...(control.children ?? []).flatMap(flatten)];

const read = (page: number) => Effect.map(devtools(Snapshot, ['take_snapshot', `${page}`]), ({ snapshot }) => flatten(snapshot));

const named = (controls: readonly Control[], role: string, name: string) => Effect.fromOption(Array.findFirst(controls, (control) => control.role === role && control.name === name), () => new Cause.NoSuchElementError(`${DASHBOARD} shows no ${role} "${name}"`));

const header = (controls: readonly Control[]) => Array.findFirst(controls, ({ name }) => Option.map(Schema.decodeUnknownOption(Header)(name), ([, stage]) => stage));

const opened = (url: string) =>
    Effect.acquireRelease(
        Effect.flatMap(devtools(Opened, ['new_page', url, '--background', ...LOAD]), ({ pages }) => Effect.fromOption(Array.findFirst(pages, Struct.get('selected')), () => new Cause.NoSuchElementError(`chrome-devtools new_page ${url} selects no page`))),
        ({ id }) => Effect.orDie(devtools(Done, ['close_page', `${id}`])),
    );

const visit = (page: number, url: string) => Effect.andThen(devtools(Done, ['navigate_page', `${page}`, '--url', url, ...LOAD]), read(page));

const save = Effect.fnUntraced(function* (page: number) {
    const { id } = yield* named(yield* read(page), 'button', 'Save draft');
    const said = yield* evaluate(page, Said, announced, [id], [SAVED]);
    return yield* said === SAVED ? Effect.void : Effect.fail(new Cause.UnknownError(said, `${DASHBOARD} Save draft answers ${said}`));
});

const choose = Effect.fnUntraced(function* (page: number, id: string, name: string, value: string) {
    yield* press(page, id);
    const options = flatten(yield* named(yield* read(page), 'listbox', name)).filter(({ role }) => role === 'option');
    const option = yield* Effect.fromOption(Array.findFirst(options, (each) => each.name === value), () => new Cause.NoSuchElementError(`${name} offers no ${value}, only ${options.map(Struct.get('name')).join(', ')}`));
    yield* press(page, option.id);
});

const set = Effect.fnUntraced(function* (page: number, want: Want) {
    const { id } = yield* named(yield* read(page), want.role, want.name);
    yield* Match.value(want).pipe(
        Match.discriminatorsExhaustive('role')({
            textbox: ({ value }) => devtools(Done, ['fill', `${page}`, id, value]),
            combobox: ({ name, value }) => choose(page, id, name, value),
            checkbox: () => press(page, id),
        }),
    );
});

const differs = (control: Control, want: Want) => (want.role === 'checkbox' ? (control.checked === true) !== want.value : control.value !== want.value);

const pixels = (image: Uint8Array) => Effect.tryPromise({ try: () => sharp(image).ensureAlpha().raw().toBuffer({ resolveWithObject: true }), catch: (cause) => new Cause.UnknownError(cause, 'sharp decodes no image from the bytes') });

const same = Effect.fnUntraced(function* (url: string, file: string) {
    const fs = yield* FileSystem.FileSystem;
    const original = HttpClient.get(url.replace(/=[\w-]+$/u, '=s0')).pipe(
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap((response) => response.arrayBuffer),
    );
    const [held, wanted] = yield* Effect.all([Effect.flatMap(original, (bytes) => pixels(new Uint8Array(bytes))), Effect.flatMap(fs.readFile(file), pixels)]);
    return held.info.width === wanted.info.width && held.info.height === wanted.info.height && held.data.equals(wanted.data);
});

const remove = Effect.fnUntraced(function* (page: number, slot: string) {
    yield* press(page, (yield* named(yield* read(page), 'button', `Remove image ${slot}`)).id);
    const confirm = yield* named(yield* read(page), 'button', 'Remove');
    const said = yield* evaluate(page, Said, announced, [confirm.id], [DELETED]);
    return yield* said === DELETED ? Effect.void : Effect.fail(new Cause.UnknownError(said, `${DASHBOARD} Remove image ${slot} answers ${said}`));
});

const upload = Effect.fnUntraced(function* (page: number, { slot, drop, file }: Image) {
    const controls = yield* read(page);
    const target = yield* Effect.fromOption(
        Array.findFirst(controls, ({ role, name }) => role === 'button' && (name === `${drop} Drop image here` || name === `${drop} * Drop image here`)),
        () => new Cause.NoSuchElementError(`${DASHBOARD} shows no ${drop} button to drop an image on`),
    );
    yield* devtools(Done, ['upload_file', `${page}`, target.id, file]);
    const outcome = yield* evaluate(page, Settled, shown, [], [slot]);
    return yield* outcome._tag === 'refused' ? Effect.fail(new Cause.UnknownError(outcome, `${DASHBOARD} refuses ${file} as ${slot}: ${outcome.text}`)) : Effect.void;
});

const pictures = Effect.fnUntraced(function* (page: number, controls: readonly Control[], files: readonly string[], icon: string) {
    const filed = (slot: string) =>
        Array.findFirst(files, (file) => {
            const [{ name, ext }, key] = [posix.parse(file), String.kebabCase(slot)];
            return ext === '.png' && (name === key || name.startsWith(`${key}-`));
        });
    const held = Record.fromEntries(Array.filterMap(controls, ({ role, name, url }) => (role === 'image' && Predicate.isString(name) && Predicate.isString(url) ? Result.succeed([name, url] as const) : Result.failVoid)));
    const shots = Array.unfold(1, (index) => Option.map(filed(`Screenshot ${index}`), (file) => [{ slot: `Screenshot ${index}`, drop: 'Localized screenshots', file }, index + 1] as const));
    const stored = Array.unfold(1, (index) => Option.map(Record.get(held, `Screenshot ${index}`), (url) => [url, index + 1] as const));
    const singles = [{ slot: 'Store icon', drop: 'Store icon', file: icon }, ...Array.getSomes(['Small promo tile', 'Marquee promo tile'].map((slot) => Option.map(filed(slot), (file) => ({ slot, drop: slot, file }))))];
    const kept = yield* Effect.forEach(Array.zip(stored, shots), ([url, { file }]) => same(url, file));
    const from = Option.getOrElse(Array.findFirstIndex(kept, (each) => !each), () => kept.length);
    const changed = yield* Effect.filter(singles, ({ slot, file }) => Option.match(Record.get(held, slot), { onNone: () => Effect.succeed(true), onSome: (url) => Effect.map(same(url, file), (each) => !each) }));
    const dropped = ['Small promo tile', 'Marquee promo tile'].filter((slot) => Record.has(held, slot) && !singles.some((single) => single.slot === slot));
    const removals = [...changed.map(Struct.get('slot')).filter((slot) => Record.has(held, slot)), ...dropped, ...stored.map((_, index) => `Screenshot ${index + 1}`).slice(from).toReversed()];
    return Array.isReadonlyArrayNonEmpty(shots)
        ? [...removals.map((slot): Change => ({ said: `remove listing image ${slot}`, apply: remove(page, slot) })), ...[...changed, ...shots.slice(from)].map((image): Change => ({ said: `upload ${image.file} as listing image ${image.slot}`, apply: upload(page, image) }))]
        : yield* new Cause.NoSuchElementError(`the builds this target depends on wrote no ${String.kebabCase('Screenshot 1')} PNG, and the store listing takes at least one screenshot`);
});

const reconcile = Effect.fnUntraced(function* (page: number, tab: string, controls: readonly Control[], wants: readonly Want[], images: readonly Change[], { file, dryRun }: { readonly file: string; readonly dryRun: boolean }) {
    const held = yield* Effect.forEach(wants, (want) => Effect.map(named(controls, want.role, want.name), (control) => [control, want] as const));
    const changes = [...held.filter(([control, want]) => differs(control, want)).map(([, want]): Change => ({ said: `set ${tab} ${want.role} "${want.name}" to ${JSON.stringify(want.value)}`, apply: set(page, want) })), ...images];
    const unstated = controls.filter(({ role, required, value, name }) => role === 'textbox' && required === true && (value === undefined || value === null || value === '') && !wants.some((want) => want.name === name)).map(Struct.get('name'));
    yield* Effect.when(new Cause.UnknownError(unstated, `${DASHBOARD} ${tab} requires ${unstated.join(', ')}, which ${file} states nothing for`), Effect.succeed(unstated.length > 0));
    yield* Effect.forEach(changes, ({ said, apply }) => (dryRun ? Console.log(`would ${said}`) : Effect.andThen(apply, Console.log(said))), { discard: true });
    yield* Effect.when(save(page), Effect.succeed(!dryRun && changes.length > 0));
    return changes.length > 0;
});

const create = Effect.fnUntraced(function* (page: number, at: string) {
    yield* press(page, (yield* named(yield* read(page), 'button', 'Add a new item')).id);
    yield* devtools(Done, ['upload_file', `${page}`, (yield* named(yield* read(page), 'button', 'Select file')).id, at]);
    const outcome = yield* evaluate(page, Settled, created, [], []);
    return yield* Outcome.match(outcome, {
        navigated: ({ url }) => Effect.fromOption(Option.fromNullishOr(ITEM.exec(url)?.pathname.groups['item']), () => new Cause.NoSuchElementError(`${DASHBOARD} navigates to ${url} after taking ${at}, which names no item`)),
        shown: () => new Cause.NoSuchElementError(`${DASHBOARD} answers ${at} with no item`),
        refused: ({ text }) => new Cause.UnknownError(outcome, `${DASHBOARD} refuses ${at}: ${text}`),
    });
});

const submit = Effect.fnUntraced(function* (page: number) {
    yield* press(page, (yield* named(yield* read(page), 'button', 'Submit for review')).id);
    const dialog = yield* Effect.fromOption(Array.findFirst(yield* read(page), ({ role }) => role === 'dialog'), () => new Cause.NoSuchElementError(`${DASHBOARD} Submit for review opens no dialog`));
    const said = flatten(dialog).flatMap(({ name }) => Array.fromNullishOr(name));
    const confirm = yield* Effect.fromOption(Array.findFirst(flatten(dialog), ({ role, name }) => role === 'button' && name === 'Submit For Review'), () => new Cause.UnknownError(said, `${DASHBOARD} Submit for review answers ${said.join(' ')}`));
    yield* evaluate(page, Said, closed, [confirm.id], []);
    return header(yield* read(page));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const install = Effect.fnUntraced(function* ({ at }: { readonly at: string }) {
    const [folder] = yield* Effect.all([Effect.flatMap(FileSystem.FileSystem, (fs) => fs.realPath(at)), connected]);
    yield* devtools(Answer, ['install_extension', folder]);
    const { extensions } = yield* devtools(Answer, ['list_extensions']);
    const { id } = yield* Effect.fromOption(Array.findFirst(extensions ?? [], ({ path }) => path === folder), () => new Cause.NoSuchElementError(`chrome-devtools list_extensions holds no extension at ${folder}`));
    const url = `chrome-extension://${id}/manifest.json`;
    const { extensionPages } = yield* devtools(Answer, ['new_page', url, '--background']);
    const page = yield* Effect.fromOption(Array.findFirst(extensionPages ?? [], (each) => each.url === url), () => new Cause.NoSuchElementError(`chrome-devtools new_page ${url} opens no extension page`));
    yield* spawn(['chrome-devtools', 'evaluate_script', '() => chrome.runtime.reload()', '--pageId', `${page.id}`, '--waitForStableDom', 'false']);
});

const publish = Effect.fnUntraced(function* ({ at, version }: { readonly at: string; readonly version: string }, store: string, token: string, { root, home }: Project) {
    const fs = yield* FileSystem.FileSystem;
    const file = join(root, home, 'store.json');
    const { item } = yield* Effect.flatMap(fs.readFileString(file), Schema.decodeUnknownEffect(Item));
    if (item === undefined) {
        return { state: `${file} states no item, which deploy--chrome creates from the first package` };
    }
    const [publisher, client] = yield* Effect.all([Config.NonEmptyString('CHROME_WEB_STORE_PUBLISHER'), HttpClient.HttpClient]);
    const api = HttpClient.filterStatusOk(HttpClient.mapRequest(client, HttpClientRequest.bearerToken(token)));
    const path = `publishers/${publisher}/items/${item}`;
    const status = Effect.flatMap(api.get(`${API}/v2/${path}:fetchStatus`), HttpClientResponse.schemaBodyJson(Status));
    const { publishedItemRevisionStatus, submittedItemRevisionStatus, takenDown, warned } = yield* status;
    const revisions = [publishedItemRevisionStatus, submittedItemRevisionStatus].filter(Predicate.isNotUndefined);
    const held = revisions.filter(({ state }) => !Schema.is(Ended)(state)).flatMap(Struct.get('distributionChannels'));
    const processed = Effect.repeat(status, { schedule: Schedule.spaced('2 seconds'), until: ({ lastAsyncUploadState }) => lastAsyncUploadState !== 'IN_PROGRESS' });
    const push = HttpClientRequest.bodyFile(HttpClientRequest.post(`${API}/upload/v2/${path}:upload`), at, { contentType: 'application/zip' }).pipe(
        Effect.flatMap((request) => api.execute(request)),
        Effect.flatMap(HttpClientResponse.schemaBodyJson(Upload)),
        Effect.flatMap(({ uploadState }) => (uploadState === 'IN_PROGRESS' ? Effect.map(processed, Struct.get('lastAsyncUploadState')) : Effect.succeed(uploadState))),
        Effect.filterOrFail(
            (state) => state === 'SUCCEEDED',
            (state) => new Cause.UnknownError(state, `${at} uploads to ${store} in state ${state}, so nothing is submitted for review`),
        ),
        Effect.andThen(api.post(`${API}/v2/${path}:publish`)),
        Effect.flatMap(HttpClientResponse.schemaBodyJson(Submitted)),
        Effect.map(({ state, warningInfo }) => [state, ...warningInfo.warnings.map(Struct.get('description'))].join(', ')),
    );
    const state = [...revisions.map((revision) => `${revision.distributionChannels.map(Struct.get('crxVersion')).join(' ')} ${revision.state}`), ...Struct.keys(Record.filter({ takenDown, warned }, Boolean))].join(', ');
    return { state: state || 'no version', ...(!held.some(({ crxVersion }) => crxVersion === version) && { push }) };
});

const deploy = Effect.fnUntraced(function* ({ at, text }: { readonly at: string; readonly text: string }, { root, home, files, dryRun }: Project & { readonly files: readonly string[]; readonly dryRun: boolean }) {
    const fs = yield* FileSystem.FileSystem;
    const file = join(root, home, 'store.json');
    const [stated, manifest] = yield* Effect.all([fs.readFileString(file), Schema.decodeUnknownEffect(Manifest)(text)]);
    const listing = yield* Schema.decodeUnknownEffect(Stored)(stated);
    const unjustified = manifest.permissions.filter((permission) => !Record.has(listing.justifications, permission));
    yield* Effect.when(new Cause.UnknownError(unjustified, `${file} justifies no permission ${unjustified.join(', ')} of ${at}`), Effect.succeed(unjustified.length > 0));
    const [repository, homepage, privacy] = yield* Effect.forEach([[], [home], [posix.join(home, 'PRIVACY.md')]], (path) => Effect.map(spawn(['gh', 'browse', '--no-browser', ...path], { cwd: root }), String.trim));
    const { status } = yield* HttpClient.get(privacy);
    const icon = yield* fs.makeTempFileScoped({ suffix: '.png' });
    const bytes = yield* fs.stream(at).pipe(
        Stream.pipeThroughChannel(Zip.decode()),
        Stream.filter(({ header }) => Glob.match(Glob.make(`{,*/}${manifest.icons['128']}`), header.path)),
        Stream.mapEffect(({ body }) => Stream.mkUint8Array(body)),
        Stream.runHead,
        Effect.flatMap(Effect.fromOption(() => new Cause.NoSuchElementError(`${at} holds no ${manifest.icons['128']}, the 128 icon its manifest names`))),
    );
    yield* fs.writeFile(icon, bytes);
    yield* connected;
    const tab = yield* opened(DASHBOARD);
    const publisher = yield* Effect.fromOption(Option.fromNullishOr(PUBLISHER.exec(tab.url)?.pathname.groups['publisher']), () => new Cause.NoSuchElementError(`${DASHBOARD} lands on ${tab.url}, which names no publisher`));
    if (listing.item === undefined && dryRun) {
        return yield* Console.log(`would create an item in ${tab.url} from ${at}, write its ID to ${file}, then fill its listing and submit it for review`);
    }
    const item = listing.item ?? (yield* create(tab.id, at));
    yield* Effect.when(
        Effect.andThen(fs.writeFileString(file, applyEdits(stated, modify(stated, ['item'], item, { getInsertionIndex: () => 0 }))), Console.log(`created item ${item} from ${at}, written to ${file}`)),
        Effect.succeed(listing.item === undefined),
    );
    const edit = (page: string) => `${DASHBOARD}/${publisher}/${item}/edit/${page}`;
    const shown = yield* visit(tab.id, edit('listing'));
    const stage = header(shown);
    const [draft, live] = [Option.exists(stage, (each) => each === 'Draft'), status === 200];
    yield* Console.log(`${edit('listing')} ${Option.getOrElse(stage, () => 'states no status')}, ${privacy} answers ${status}`);
    yield* Effect.when(new Cause.UnknownError(status, `${privacy} answers ${status}, so nothing changes on the published item ${item} until it answers 200`), Effect.succeed(!live && !draft && !dryRun));
    const settings = { file, dryRun };
    const images = yield* pictures(tab.id, shown, files, icon);
    const listed = yield* reconcile(
        tab.id,
        'listing',
        shown,
        [
            { role: 'textbox', name: 'Description*', value: listing.description },
            { role: 'combobox', name: 'Category', value: listing.category },
            { role: 'textbox', name: 'Homepage URL', value: homepage },
            { role: 'textbox', name: 'Support URL', value: new URL('issues', `${repository}/`).href },
        ],
        images,
        settings,
    );
    const asked = yield* visit(tab.id, edit('privacy'));
    const disclosed = yield* reconcile(
        tab.id,
        'privacy',
        asked,
        [
            { role: 'textbox', name: 'Single purpose description*', value: listing.purpose },
            ...Record.collect(listing.justifications, (permission, value): Want => ({ role: 'textbox', name: `${permission} justification*`, value })).filter(({ name }) => asked.some((control) => control.role === 'textbox' && control.name === name)),
            ...Array.filterMap(asked, ({ role, name }) => (role === 'checkbox' && Predicate.isString(name) ? Result.succeed<Want>({ role, name, value: Schema.is(Data)(name) ? listing.data.includes(name) : true }) : Result.failVoid)),
            { role: 'textbox', name: 'Privacy policy URL*', value: privacy },
        ],
        [],
        settings,
    );
    return yield* Match.value({ due: listed || disclosed || listing.item === undefined || draft, dryRun, live }).pipe(
        Match.when({ due: false }, () => Console.log(`${item} holds what ${file} and the builds state, so nothing is submitted`)),
        Match.when({ dryRun: true }, () => Console.log(`would submit ${item} for review`)),
        Match.when({ live: false }, () => new Cause.UnknownError(status, `${item} saved as a draft, and ${privacy} answers ${status}, so nothing is submitted for review until it answers 200`)),
        Match.orElse(() => Effect.flatMap(submit(tab.id), (after) => Console.log(`submitted ${item} for review, ${Option.getOrElse(after, () => 'which states no status')}`))),
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export const Chrome = { store: DASHBOARD, install, publish, deploy } as const;
export type { HttpClientError, Scope };
