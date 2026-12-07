import { join, parse, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { versionActions } from '@rasm/nx/version-actions';
import { readZipEntry } from '@rasm/nx/zip';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, Effect, FileSystem, Function, Match, Option, Record, Schema, String, Struct } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';
import { DevTools } from '#/devtools';
import { Chrome } from '#/manifest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const IMAGES = {
    'Store icon': { drop: 'Store icon', many: false },
    Screenshot: { drop: 'Global screenshots', many: true },
    'Small promo tile': { drop: 'Small promo tile', many: false },
    'Marquee promo tile': { drop: 'Marquee promo tile', many: false },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

const JsonString = Schema.fromJsonString(Schema.String);

// --- [ERRORS] --------------------------------------------------------------------------

class DeployDone extends Schema.TaggedError<DeployDone, { readonly brand: unique symbol }>()('DeployDone', {
    lines: Schema.Array(Schema.String),
}) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePixels = Effect.fnUntraced(function* (bytes: Uint8Array, source: string) {
    const { default: sharp } = yield* Effect.tryPromise({
        try: () => import('sharp'),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to load sharp image decoder'),
    });
    return yield* Effect.tryPromise({
        try: () => sharp(bytes).ensureAlpha().raw().toBuffer({ resolveWithObject: true }),
        catch: (cause) => new Cause.UnknownError(cause, `sharp decodes no image from ${source}`),
    });
});

const identicalImage = Effect.fnUntraced(function* ({ id, url }: DevTools['Control'], file: string) {
    const fs = yield* FileSystem.FileSystem;
    const served = yield* Effect.fromOption(Option.fromNullishOr(url), () => new Cause.NoSuchElementError(`${Chrome.DASHBOARD} image ${id} states no URL`));
    const original = HttpClient.get(served.replace(/[=][\w-]+$/u, '=s0')).pipe(
        Effect.flatMap(HttpClientResponse.filterStatusOk),
        Effect.flatMap((response) => response.arrayBuffer),
        Effect.flatMap((buffer) => decodePixels(new Uint8Array(buffer), served)),
    );
    const [held, wanted] = yield* Effect.all([original, Effect.flatMap(fs.readFile(file), (bytes) => decodePixels(bytes, file))], { concurrency: 'unbounded' });
    return held.info.width === wanted.info.width && held.info.height === wanted.info.height && held.data.equals(wanted.data);
});

const quoteJson = (value: string): string => Option.getOrElse(Schema.encodeOption(JsonString)(value), () => value);

const removeImage = (page: string, alt: string) =>
    Effect.flatMap(Schema.encodeEffect(JsonString)(alt), (quoted) => Effect.andThen(DevTools.press(page, 'button', `Remove image ${alt}`, { kind: 'present', value: DevTools.MODAL }), DevTools.press(page, 'button', 'Remove', { kind: 'absent', value: `img[alt=${quoted}]` })));

const uploadImage = (page: string, drop: string, file: string, alt: string) =>
    Effect.all([DevTools.read(page), Schema.encodeEffect(JsonString)(alt)]).pipe(
        Effect.flatMap(([shown, quoted]) =>
            Effect.fromOption(
                Array.findFirst(shown, ({ role, name = '' }) => role === 'button' && name.startsWith(drop) && name.endsWith('Drop image here')),
                () => new Cause.NoSuchElementError(`${Chrome.DASHBOARD} offers no ${drop} drop target`),
            ).pipe(Effect.flatMap(({ id }) => DevTools.act(page, { kind: 'present', value: `img[alt=${quoted}]` }, DevTools.call('upload_file', page, id, file)))),
        ),
    );

const planImages = (page: string, controls: readonly DevTools['Control'][], files: readonly string[]) =>
    Effect.map(
        Effect.forEach(
            Record.toEntries(IMAGES),
            Effect.fnUntraced(function* ([group, { drop, many }]) {
                const key = String.kebabCase(group);
                const wanted = files.filter((file) => {
                    const { name, ext } = parse(file);
                    return ext === '.png' && (name === key || name.startsWith(`${key}-`));
                });
                const held = controls.filter(({ role, name = '' }) => role === 'image' && (name === group || name.startsWith(`${group} `)));
                const alt = (index: number) => (many ? `${group} ${index + 1}` : group);
                const same = held.length === wanted.length && (yield* Effect.forEach(Array.zip(held, wanted), ([image, file]) => identicalImage(image, file), { concurrency: 'unbounded' })).every(Function.identity);
                return same ? [] : [...held.toReversed().map(({ name = '' }) => ({ said: `remove image ${name}`, apply: removeImage(page, name) })), ...wanted.map((file, index) => ({ said: `upload ${file} as image ${alt(index)}`, apply: uploadImage(page, drop, file, alt(index)) }))];
            }),
        ),
        Array.flatten,
    );

const planSettings = (page: string, controls: readonly DevTools['Control'][], fields: Record.ReadonlyRecord<string, string>, data: readonly string[]) =>
    controls.flatMap(({ role, name = '', value, checked = false }) =>
        Match.value(role).pipe(
            Match.when('checkbox', () => (checked === (Schema.is(Chrome.DataCategory)(name) ? data.includes(name) : true) ? [] : [{ said: `${checked ? 'clear' : 'check'} "${name}"`, apply: DevTools.press(page, 'checkbox', name) }])),
            Match.when(Match.is('textbox', 'combobox'), (kind) => Option.toArray(Record.get(fields, name)).flatMap((want) => (want === value ? [] : [{ said: `set ${kind} "${name}" to ${quoteJson(want)}`, apply: { textbox: DevTools.fill, combobox: DevTools.choose }[kind](page, name, want) }]))),
            Match.orElse(() => []),
        ),
    );

const findPackedArchives = Effect.fnUntraced(function* (root: string, projectName: string, targetName: string, written: readonly string[]) {
    const candidates = written.filter((file) => file.endsWith('.zip') && !posix.basename(file).startsWith('.')).map((file) => join(root, file));
    const archives = yield* Effect.filterMapEffect(candidates, (archive) =>
        Chrome.readArchiveManifest(archive).pipe(
            Effect.map((manifest) => ({ archive, manifest })),
            Effect.result,
        ),
    );
    return yield* Array.match(archives, {
        onEmpty: () => Effect.fail(new Cause.NoSuchElementError(`${projectName}:${targetName} finds no ${Chrome.MANIFEST_FILE} it takes in what ${written.length > 0 ? 'its builds wrote' : 'its folder holds'}`)),
        onNonEmpty: Effect.succeed,
    });
});

const runDeployArchive = Effect.fnUntraced(function* (archive: string, manifest: Chrome['Manifest'], projectDir: string, files: readonly string[], dryRun: boolean) {
    const fs = yield* FileSystem.FileSystem;
    const storeFile = join(projectDir, Chrome.STORE_FILE);
    const declared = yield* fs.readFileString(storeFile);
    const listing = yield* Chrome.decodeStore(declared, storeFile);
    const mark = yield* Effect.fromOption(Record.get(manifest.icons, '128'), () => new Cause.NoSuchElementError(`${archive} names no 128 icon, the store icon`));
    const browse = (...path: readonly string[]) => Effect.map(run(['gh', 'browse', '--no-browser', ...path], { cwd: projectDir }), ({ stdout }) => String.trim(stdout));
    const [repository, homepage, privacy, stage] = yield* Effect.all([browse(), browse('.'), browse('PRIVACY.md'), fs.makeTempDirectoryScoped(), DevTools.connect], { concurrency: 'unbounded' });
    const icon = join(stage, 'store-icon.png');
    yield* Effect.all([Effect.flatMap(HttpClient.get(privacy), HttpClientResponse.filterStatusOk), Effect.flatMap(readZipEntry(archive, mark), (bytes) => fs.writeFile(icon, bytes))], { concurrency: 'unbounded' });
    const opened = yield* DevTools.openDashboard;
    const page = `${opened.id}`;
    const publisher = yield* Effect.fromOption(Option.fromNullishOr(DevTools.DEVCONSOLE.exec(opened.url)?.pathname.groups['publisher']), () => new Cause.NoSuchElementError(`${Chrome.DASHBOARD} lands on ${opened.url}, which names no publisher`));
    yield* listing.item === undefined && dryRun ? Effect.fail(DeployDone.make({ lines: [`would create an item from ${archive} at ${opened.url}, write its ID to ${storeFile}, then set its listing and submit it for review`] })) : Effect.void;
    const createItem = Effect.gen(function* () {
        yield* DevTools.press(page, 'button', 'Add a new item', { kind: 'present', value: DevTools.MODAL });
        const uploaded = yield* Effect.exit(DevTools.act(page, { kind: 'item', value: DevTools.DEVCONSOLE.pathname }, DevTools.call('upload_file', page, (yield* DevTools.named(page, 'button', 'Select file')).id, archive)));
        const created = yield* Effect.catch(DevTools.shownItem(page), (error) => Effect.andThen(uploaded, Effect.fail(error)));
        yield* fs.writeFileString(storeFile, applyEdits(declared, modify(declared, ['item'], created, { getInsertionIndex: () => 0, formattingOptions: versionActions.detectJsonFormatting(declared) })));
        yield* Console.log(`created item ${created} from ${archive}, its ID written to ${storeFile}`);
        return created;
    });
    const item = listing.item ?? (yield* createItem);
    const fields: Record.ReadonlyRecord<string, string> = {
        'Description*': listing.description,
        Category: listing.category,
        'Homepage URL': homepage,
        'Support URL': new URL('issues', `${repository.replace(/\/+$/u, '')}/`).href,
        'Single purpose description*': listing.purpose,
        'Privacy policy URL*': privacy,
        ...Record.mapKeys(listing.justifications, (permission) => `${permission} justification*`),
    };
    const tabs = { listing: (controls: readonly DevTools['Control'][]) => planImages(page, controls, [...files, icon]), privacy: () => Effect.succeed([]) };
    const openTab = (tab: 'listing' | 'privacy') => Effect.andThen(DevTools.call('navigate_page', page, '--url', `${Chrome.DASHBOARD}/${publisher}/${item}/edit/${tab}`, ...DevTools.LOAD), DevTools.read(page));
    const planned = yield* Effect.forEach(
        Record.toEntries(tabs),
        Effect.fnUntraced(function* ([tab, offered]) {
            const controls = yield* openTab(tab);
            return { tab, controls, changes: [...planSettings(page, controls, fields, listing.data), ...(yield* offered(controls))] };
        }),
    );
    const shown = planned.flatMap(({ controls }) => controls.filter(({ role }) => role === 'textbox' || role === 'combobox'));
    const unstated = shown.filter(({ name = '', value = '', required = false }) => required && value === '' && !Record.has(fields, name)).map(({ name }) => name);
    const unshown = Record.keys(fields).filter((name) => !shown.some((control) => control.name === name));
    const refused = [...(unstated.length > 0 ? [`requires ${unstated.join(', ')}, which ${storeFile} states nothing for`] : []), ...(unshown.length > 0 ? [`shows no field ${unshown.join(', ')}, which ${storeFile} and the builds state`] : [])];
    yield* Array.match(refused, {
        onEmpty: () => Effect.void,
        onNonEmpty: (reasons) => Effect.fail(new Cause.NoSuchElementError(`${Chrome.DASHBOARD} ${reasons.join(', and ')}`)),
    });
    const changed = planned.filter(({ changes }) => changes.length > 0);
    const draft = Option.contains(DevTools.itemStatus(planned.flatMap(Struct.get('controls'))), 'Draft');
    yield* draft || listing.item === undefined || changed.length > 0 ? Effect.void : Effect.fail(DeployDone.make({ lines: [`${item} lists what ${storeFile} and the store images state, so nothing is submitted`] }));
    yield* dryRun ? Effect.fail(DeployDone.make({ lines: [...changed.flatMap(Struct.get('changes')).map(({ said }) => `would ${said}`), `would submit ${item} for review`] })) : Effect.void;
    yield* Effect.forEach(
        changed,
        Effect.fnUntraced(function* ({ tab, changes }) {
            yield* openTab(tab);
            yield* Effect.forEach(changes, ({ said, apply }) => Effect.andThen(apply, Console.log(said)), { discard: true });
            yield* DevTools.press(page, 'button', 'Save draft', { kind: 'said', value: 'Item saved.' });
        }),
        { discard: true },
    );
    yield* DevTools.press(page, 'button', 'Submit for review', { kind: 'present', value: DevTools.MODAL });
    const dialog = DevTools.flatten(
        yield* Effect.fromOption(
            Array.findFirst(yield* DevTools.read(page), ({ role, modal }) => role === 'dialog' && modal === true),
            () => new Cause.NoSuchElementError(`${Chrome.DASHBOARD} Submit for review opens no dialog`),
        ),
    );
    const confirm = yield* Effect.fromOption(
        Array.findFirst(dialog, ({ role, name }) => role === 'button' && name === 'Submit For Review'),
        () => new Cause.UnknownError(dialog, `${Chrome.DASHBOARD} answers Submit for review with ${dialog.flatMap(({ name }) => Array.fromNullishOr(name)).join(' ')}`),
    );
    yield* DevTools.act(page, { kind: 'absent', value: DevTools.MODAL }, DevTools.call('click', page, confirm.id));
    return yield* Console.log(`submitted ${item} for review, ${Option.getOrElse(DevTools.itemStatus(yield* DevTools.read(page)), () => 'which states no status')}`);
});

const deployArchive = (archive: string, manifest: Chrome['Manifest'], projectDir: string, files: readonly string[], dryRun: boolean) => runDeployArchive(archive, manifest, projectDir, files, dryRun).pipe(Effect.catchTag('DeployDone', ({ lines }) => Effect.forEach(lines, Console.log, { discard: true })));

// --- [COMPOSITION] ---------------------------------------------------------------------

const deployExtension = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints each change in place of making it, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        outputsOf: Schema.String.annotate({ description: 'Target whose dependency outputs on disk the run reads in place of its own, so a preview runs no build' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Brings the Chrome Web Store item of a packed extension to what store.json, PRIVACY.md, and store images state',
    }),
    function* ({ dryRun, outputsOf }, { files, outputs, project, root, targetName = 'deploy' }) {
        const written = yield* outputsOf === undefined ? files : outputs(outputsOf);
        const archives = yield* findPackedArchives(root, project.name, targetName, written);
        const projectDir = join(root, project.data.root);
        const absoluteFiles = written.map((file) => join(root, file));
        yield* Effect.forEach(archives, ({ archive, manifest }) => Effect.scoped(deployArchive(archive, manifest, projectDir, absoluteFiles, dryRun)), { discard: true }).pipe(Effect.provide(FetchHttpClient.layer));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { deployExtension };
