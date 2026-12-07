import { join, parse, posix } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { versionActions } from '@rasm/nx/version-actions';
import { readZipEntry } from '@rasm/nx/zip';
import { run } from '@rasm/process/run';
import { Array, Cause, Console, Effect, Equal, FileSystem, Formatter, Function, Match, Option, Pull, Record, Schema, String } from 'effect';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { applyEdits, modify } from 'jsonc-parser';
import { DevTools } from '#/devtools';
import { Listing } from '#/listing';
import { Manifest } from '#/manifest';
import { WebStore } from '#/web-store';

// --- [CONSTANTS] -----------------------------------------------------------------------

const IMAGES = {
    'Store icon': { drop: 'Store icon', many: false },
    Screenshot: { drop: 'Global screenshots', many: true },
    'Small promo tile': { drop: 'Small promo tile', many: false },
    'Marquee promo tile': { drop: 'Marquee promo tile', many: false },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const pixels = Effect.fnUntraced(function* <E, R>(bytes: Effect.Effect<ArrayBuffer | Uint8Array, E, R>, source: string) {
    const [{ default: sharp }, held] = yield* Effect.all([Effect.tryPromise({ try: () => import('sharp'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load sharp image decoder') }), bytes]);
    return yield* Effect.tryPromise({
        try: () => sharp(held).ensureAlpha().raw().toBuffer({ resolveWithObject: true }),
        catch: (cause) => new Cause.UnknownError(cause, `sharp decodes no image from ${source}`),
    });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const deployExtension = executor(
    Schema.Struct({
        dryRun: Schema.Boolean.annotate({ description: 'Prints each change in place of making it, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
        outputsOf: Schema.String.annotate({ description: 'Target whose dependency outputs on disk the run reads in place of its own, so a preview runs no build' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Brings the Chrome Web Store item of a packed extension to what store.json, PRIVACY.md, and store images state',
    }),
    function* ({ dryRun, outputsOf }, { files, outputs, project, root, targetName = 'deploy' }) {
        const fs = yield* FileSystem.FileSystem;
        const written = (yield* outputsOf === undefined ? files : outputs(outputsOf)).map((file) => join(root, file));
        const projectDir = join(root, project.data.root);
        const storeFile = join(projectDir, Listing.file);
        const archives = yield* Effect.filterMapEffect(
            written.filter((file) => file.endsWith('.zip') && !posix.basename(file).startsWith('.')),
            (archive) =>
                Manifest.read(archive).pipe(
                    Effect.map((manifest) => ({ archive, manifest })),
                    Effect.result,
                ),
        ).pipe(Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`${project.name}:${targetName} finds no ${Manifest.file} it takes in what ${Array.isReadonlyArrayNonEmpty(written) ? 'its builds wrote' : 'its folder holds'}`)));
        yield* Effect.forEach(
            archives,
            Effect.fnUntraced(
                function* ({ archive, manifest }) {
                    const declared = yield* fs.readFileString(storeFile);
                    const listing = yield* Listing.decode(declared, storeFile);
                    const mark = yield* Effect.fromOption(Record.get(manifest.icons, '128'), () => new Cause.NoSuchElementError(`${archive} names no 128 icon, the store icon`));
                    const [{ repository, homepage, privacy }, stage] = yield* Effect.all(
                        [
                            Effect.all(
                                Record.map({ repository: [], homepage: ['.'], privacy: ['PRIVACY.md'] }, (path: readonly string[]) => Effect.map(run(['gh', 'browse', '--no-browser', ...path], { cwd: projectDir }), ({ stdout }) => String.trim(stdout))),
                                { concurrency: 'unbounded' },
                            ),
                            fs.makeTempDirectoryScoped(),
                            DevTools.connect,
                        ],
                        { concurrency: 'unbounded' },
                    );
                    const icon = join(stage, 'store-icon.png');
                    yield* Effect.all([Effect.flatMap(HttpClient.get(privacy), HttpClientResponse.filterStatusOk), Effect.flatMap(readZipEntry(archive, mark), (bytes) => fs.writeFile(icon, bytes))], { concurrency: 'unbounded' });
                    const page = yield* DevTools.open(WebStore.dashboard);
                    const publisher = yield* Effect.fromOption(Option.fromNullishOr(DevTools.pattern.exec(page.url)?.pathname.groups['publisher']), () => new Cause.NoSuchElementError(`${WebStore.dashboard} lands on ${page.url}, which names no publisher`));
                    yield* Effect.when(Cause.done(`would create an item from ${archive} at ${page.url}, write its ID to ${storeFile}, then set its listing and submit it for review`), Effect.succeed(listing.item === undefined && dryRun));
                    const item =
                        listing.item ??
                        (yield* page.press('button', 'Add a new item', { _tag: 'Present', value: DevTools.modal }).pipe(
                            Effect.andThen(page.named('button', 'Select file')),
                            Effect.flatMap(({ id }) => Effect.exit(page.act({ _tag: 'Item', value: DevTools.pattern.pathname }, DevTools.invoke('upload_file', `${page.id}`, id, archive)))),
                            Effect.flatMap((uploaded) => Effect.catch(page.item, (error) => Effect.andThen(uploaded, Effect.fail(error)))),
                            Effect.tap((created) => fs.writeFileString(storeFile, applyEdits(declared, modify(declared, ['item'], created, { getInsertionIndex: () => 0, formattingOptions: versionActions.detectJsonFormatting(declared) })))),
                            Effect.tap((created) => Console.log(`created item ${created} from ${archive}, its ID written to ${storeFile}`)),
                        ));
                    const fields: Record.ReadonlyRecord<string, string> = {
                        'Description*': listing.description,
                        Category: listing.category,
                        'Homepage URL': homepage,
                        'Support URL': new URL('issues', `${repository.replace(/\/+$/u, '')}/`).href,
                        'Single purpose description*': listing.purpose,
                        'Privacy policy URL*': privacy,
                        ...Record.mapKeys(listing.justifications, (permission) => `${permission} justification*`),
                    };
                    const settings = (controls: Effect.Success<typeof page.read>) =>
                        controls.flatMap(({ role, name = '', value, checked = false }) =>
                            Match.value(role).pipe(
                                Match.when('checkbox', () => (checked === (!Schema.is(Listing.fields.data.value)(name) || listing.data.includes(name)) ? [] : [{ said: `${checked ? 'clear' : 'check'} "${name}"`, apply: page.press('checkbox', name) }])),
                                Match.when(Match.is('textbox', 'combobox'), (kind) =>
                                    Option.match(Record.get(fields, name), {
                                        onNone: Array.empty,
                                        onSome: (want) => (want === value ? [] : [{ said: `set ${kind} "${name}" to ${Formatter.formatJson(want)}`, apply: kind === 'textbox' ? page.fill(name, want) : page.choose(name, want) }]),
                                    }),
                                ),
                                Match.orElse(() => []),
                            ),
                        );
                    const base = `${WebStore.dashboard}/${publisher}/${item}/edit`;
                    const listed = yield* page.navigate(`${base}/listing`);
                    const images = yield* Effect.forEach(
                        Record.toEntries(IMAGES),
                        Effect.fnUntraced(function* ([group, { drop, many }]) {
                            const key = String.kebabCase(group);
                            const wanted = [...written, icon].filter((file) => {
                                const { name, ext } = parse(file);
                                return ext === '.png' && (name === key || name.startsWith(`${key}-`));
                            });
                            const held = listed.filter(({ role, name = '' }) => role === 'image' && (name === group || name.startsWith(`${group} `)));
                            const alt = (index: number) => (many ? `${group} ${index + 1}` : group);
                            const same = held.length === wanted.length && (yield* Effect.forEach(Array.zip(held, wanted), ([image, file]) => Effect.zipWith(pixels(DevTools.image(image), image.url ?? image.id), pixels(fs.readFile(file), file), Equal.equals), { concurrency: 'unbounded' })).every(Function.identity);
                            return same ? [] : [...held.toReversed().map(({ name = '' }) => ({ said: `remove image ${name}`, apply: page.remove(name) })), ...wanted.map((file, index) => ({ said: `upload ${file} as image ${alt(index)}`, apply: page.upload(drop, file, alt(index)) }))];
                        }),
                    );
                    const policy = yield* page.navigate(`${base}/privacy`);
                    const planned = [
                        { tab: 'listing', changes: [...settings(listed), ...Array.flatten(images)] },
                        { tab: 'privacy', changes: settings(policy) },
                    ].filter(({ changes }) => Array.isReadonlyArrayNonEmpty(changes));
                    const shown = [...listed, ...policy].filter(({ role }) => role === 'textbox' || role === 'combobox');
                    const refused = [
                        { names: shown.filter(({ name = '', value = '', required = false }) => required && value === '' && !Record.has(fields, name)).map(({ name }) => name), said: 'requires', why: `${storeFile} states nothing for` },
                        { names: Record.keys(fields).filter((name) => !shown.some((control) => control.name === name)), said: 'shows no field', why: `${storeFile} and the builds state` },
                    ]
                        .filter(({ names }) => Array.isReadonlyArrayNonEmpty(names))
                        .map(({ names, said, why }) => `${said} ${names.join(', ')}, which ${why}`);
                    yield* Effect.when(new Cause.NoSuchElementError(`${WebStore.dashboard} ${refused.join(', and ')}`), Effect.succeed(Array.isReadonlyArrayNonEmpty(refused)));
                    yield* Effect.when(Cause.done(`${item} lists what ${storeFile} and the store images state, so nothing is submitted`), Effect.succeed(!Option.contains(DevTools.status([...listed, ...policy]), 'Draft') && listing.item !== undefined && Array.isReadonlyArrayEmpty(planned)));
                    yield* Effect.when(Cause.done([...planned.flatMap(({ changes }) => changes).map(({ said }) => `would ${said}`), `would submit ${item} for review`].join('\n')), Effect.succeed(dryRun));
                    yield* Effect.forEach(
                        planned,
                        Effect.fnUntraced(function* ({ tab, changes }) {
                            yield* page.navigate(`${base}/${tab}`);
                            yield* Effect.forEach(changes, ({ said, apply }) => Effect.andThen(apply, Console.log(said)), { discard: true });
                            yield* page.press('button', 'Save draft', { _tag: 'Said', value: 'Item saved.' });
                        }),
                        { discard: true },
                    );
                    yield* page.press('button', 'Submit for review', { _tag: 'Present', value: DevTools.modal });
                    const dialog = DevTools.flatten(
                        yield* Effect.fromOption(
                            Array.findFirst(yield* page.read, ({ role, modal }) => role === 'dialog' && modal === true),
                            () => new Cause.NoSuchElementError(`${WebStore.dashboard} Submit for review opens no dialog`),
                        ),
                    );
                    const confirm = yield* Effect.fromOption(
                        Array.findFirst(dialog, ({ role, name }) => role === 'button' && name === 'Submit For Review'),
                        () => new Cause.UnknownError(dialog, `${WebStore.dashboard} answers Submit for review with ${dialog.flatMap(({ name }) => Array.fromNullishOr(name)).join(' ')}`),
                    );
                    yield* page.act({ _tag: 'Absent', value: DevTools.modal }, DevTools.invoke('click', `${page.id}`, confirm.id));
                    yield* Console.log(`submitted ${item} for review, ${Option.getOrElse(DevTools.status(yield* page.read), () => 'which states no status')}`);
                },
                Effect.scoped,
                Pull.catchDone(Console.log),
            ),
            { discard: true },
        ).pipe(Effect.provide(FetchHttpClient.layer));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { deployExtension };
