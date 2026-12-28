import { parse } from 'node:path';
import { Array, Data, Effect, Equal, FileSystem, Formatter, Function, Match, Option, Record, Schedule, Schema, Stream, String, Struct } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { DevTools } from '#/devtools.node';
import { ExtensionError } from '#/errors';
import { WebStoreClient } from '#/web-store/client';
import { WebStoreItem } from '#/web-store/item';

// --- [VALUES] --------------------------------------------------------------------------

const ITEM_PATH = '/webstore/devconsole/:publisher/:item([a-p]{32}){/*}?';
const HOME_PATTERN = new URLPattern({ pathname: '/webstore/devconsole/:publisher{/*}?' });
const MODAL_SELECTOR = '[aria-modal=true]';
const SAVE_DRAFT = 'Save draft';
const IMAGES = { 'Store icon': { dropTarget: 'Store icon', isMultiple: false }, Screenshot: { dropTarget: 'Global screenshots', isMultiple: true }, 'Small promo tile': { dropTarget: 'Small promo tile', isMultiple: false }, 'Marquee promo tile': { dropTarget: 'Marquee promo tile', isMultiple: false } } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type AccessibilityNode = Effect.Success<DevTools['snapshot']>[number];

class WebStoreDashboard extends Data.Class<{ readonly page: DevTools; readonly publisher: string }> {
    static readonly open = Effect.gen(function* () {
        yield* DevTools.connect;
        const page = yield* DevTools.open(WebStoreClient.dashboardUrl);
        const publisher = yield* Effect.fromOption(Option.fromNullishOr(HOME_PATTERN.exec(page.url)?.pathname.groups['publisher']), () => ExtensionError.of({ _tag: 'Missing', expected: 'a publisher' }, page.url));
        return new WebStoreDashboard({ page, publisher });
    });

    create(archive: string) {
        const { page } = this;
        const item = page.find(([{ url }]) => Option.flatMapNullishOr(Option.fromNullishOr(url), (address) => new URLPattern({ pathname: ITEM_PATH }).exec(address)?.pathname.groups['item']), 'an item page');
        return page.click('button', 'Add a new item', { _tag: 'Attached', value: MODAL_SELECTOR }).pipe(
            Effect.andThen(Effect.exit(page.upload((name) => name === 'Select file', archive, { _tag: 'Located', value: ITEM_PATH }))),
            Effect.flatMap((uploadExit) => Effect.catch(item, (error) => Effect.andThen(uploadExit, Effect.fail(error)))),
        );
    }

    compare(itemId: string, { item, images, homepage, support, privacy }: { readonly item: WebStoreItem; readonly images: readonly string[]; readonly homepage: string; readonly support: string; readonly privacy: string }) {
        const fields: Record.ReadonlyRecord<string, string> = {
            'Description*': item.description,
            Category: item.category,
            'Homepage URL': homepage,
            'Support URL': support,
            'Single purpose description*': item.purpose,
            'Privacy policy URL*': privacy,
            ...Record.mapKeys(item.justifications, (permission) => `${permission} justification*`),
        };
        return Effect.gen({ self: this }, function* () {
            const listingTab = yield* this.#edit(itemId, 'listing');
            const imageChanges = yield* this.#images(listingTab, images);
            const privacyTab = yield* this.#edit(itemId, 'privacy');
            const controls = [...listingTab, ...privacyTab];
            const inputs = controls.filter(({ role }) => isInput(role));
            const mismatches = [
                ...inputs.filter(({ name = '', value = '', required = false }) => required && value === '' && !Record.has(fields, name)).map(({ name }) => `requires ${name}, which nothing states`),
                ...Array.difference(
                    Record.keys(fields),
                    inputs.flatMap(({ name }) => Array.fromNullishOr(name)),
                ).map((name) => `shows no field ${name}`),
            ];
            yield* Array.match(mismatches, { onEmpty: () => Effect.void, onNonEmpty: (reasons) => Effect.fail(ExtensionError.of({ _tag: 'Refused', detail: reasons.join(', and ') }, WebStoreClient.dashboardUrl)) });
            return {
                status: statusOf(controls),
                changes: [
                    { tab: 'listing', edits: [...this.#fieldChanges(listingTab, fields, item.dataUsage), ...imageChanges] },
                    { tab: 'privacy', edits: this.#fieldChanges(privacyTab, fields, item.dataUsage) },
                ].flatMap(({ tab, edits }) => edits.map((edit) => ({ ...edit, tab }))),
            };
        });
    }

    save(itemId: string, changes: Effect.Success<ReturnType<WebStoreDashboard['compare']>>['changes']) {
        return Stream.fromIterable(Record.toEntries(Array.groupBy(changes, Struct.get('tab')))).pipe(
            Stream.flatMap(([tab, edits]) =>
                Stream.fromEffect(this.#edit(itemId, tab)).pipe(
                    Stream.flatMap(() => Stream.fromIterable(edits)),
                    Stream.mapEffect(({ description, apply }) => Effect.as(apply, description)),
                    Stream.concat(Stream.fromEffectDrain(this.page.click('button', SAVE_DRAFT, { _tag: 'Announced', value: 'Item saved.' }))),
                ),
            ),
        );
    }

    submit() {
        const { page } = this;
        return Effect.gen(function* () {
            yield* page.click('button', 'Submit for review', { _tag: 'Attached', value: MODAL_SELECTOR });
            const dialog = yield* page.find(
                Array.findFirst(({ role, modal }: AccessibilityNode) => role === 'dialog' && modal === true),
                'a dialog on Submit for review',
            );
            const controls = DevTools.flatten(dialog);
            yield* controls.some(({ role, name }) => role === 'button' && name === 'Submit For Review') ? Effect.void : Effect.fail(ExtensionError.of({ _tag: 'Refused', detail: controls.flatMap(({ name }) => Array.fromNullishOr(name)).join(' ') }, `${WebStoreClient.dashboardUrl} Submit for review`));
            yield* page.click('button', 'Submit For Review', { _tag: 'Detached', value: MODAL_SELECTOR });
            return statusOf(yield* page.snapshot);
        });
    }

    #edit(itemId: string, tab: string) {
        const isRendered = (controls: readonly AccessibilityNode[]) => controls.some(({ role, name }) => isInput(role) || (role === 'button' && name === SAVE_DRAFT));
        return Effect.filterOrElse(this.page.navigate(`${WebStoreClient.dashboardUrl}/${this.publisher}/${itemId}/edit/${tab}`), isRendered, () => Effect.repeat(this.page.snapshot, { until: isRendered, schedule: Schedule.during('1 minute') }));
    }

    #fieldChanges(controls: readonly AccessibilityNode[], fields: Record.ReadonlyRecord<string, string>, dataUsage: WebStoreItem['dataUsage']) {
        const { page } = this;
        return controls.flatMap(({ role, name = '', value, checked = false }) =>
            Match.value(role).pipe(
                Match.when('checkbox', () => (checked === (!isDatum(name) || dataUsage.includes(name)) ? [] : [{ description: `${checked ? 'clear' : 'check'} "${name}"`, apply: page.click('checkbox', name) }])),
                Match.when(isInput, (kind) => Option.match(Record.get(fields, name), { onNone: Array.empty, onSome: (target) => (target === value ? [] : [{ description: `set ${kind} "${name}" to ${Formatter.formatJson(target)}`, apply: kind === 'textbox' ? page.fill(name, target) : page.choose(name, target) }]) })),
                Match.orElse(() => []),
            ),
        );
    }

    #images(controls: readonly AccessibilityNode[], images: readonly string[]) {
        const { page } = this;
        return Effect.forEach(
            Record.toEntries(IMAGES),
            Effect.fnUntraced(function* ([group, { dropTarget, isMultiple }]) {
                const fs = yield* FileSystem.FileSystem;
                const key = String.kebabCase(group);
                const alt = (index: number) => (isMultiple ? `${group} ${index + 1}` : group);
                const files = images.filter((file) => {
                    const { name, ext } = parse(file);
                    return ext === '.png' && (name === key || name.startsWith(`${key}-`));
                });
                const currentImages = controls.filter(({ role, name = '' }) => role === 'image' && (name === group || name.startsWith(`${group} `)));
                const isSame = Effect.fnUntraced(function* ([{ id, url }, file]: [AccessibilityNode, string]) {
                    const address = yield* Effect.fromOption(Option.fromNullishOr(url), () => ExtensionError.of({ _tag: 'Missing', expected: 'a URL' }, `image ${id}`));
                    const download = HttpClient.get(address.replace(/[=][\w\-]+$/v, '=s0')).pipe(Effect.flatMap(HttpClientResponse.filterStatusOk), Effect.flatMap(Struct.get('arrayBuffer')));
                    const [original, replacement] = yield* Effect.all([Effect.flatMap(download, (bytes) => pixels(bytes, address)), Effect.flatMap(fs.readFile(file), (bytes) => pixels(bytes, file))], { concurrency: 'unbounded' });
                    return Equal.equals(original, replacement);
                });
                const isUnchanged = currentImages.length === files.length && (yield* Effect.forEach(Array.zip(currentImages, files), isSame, { concurrency: 'unbounded' })).every(Function.identity);
                const removals = currentImages.toReversed().map(({ name = '' }) => ({ description: `remove image ${name}`, apply: Effect.andThen(page.click('button', `Remove image ${name}`, { _tag: 'Attached', value: MODAL_SELECTOR }), page.click('button', 'Remove', { _tag: 'Detached', value: imageOf(name) })) }));
                const uploads = files.map((file, index) => ({ description: `upload ${file} as image ${alt(index)}`, apply: page.upload((name) => name.startsWith(dropTarget) && name.endsWith('Drop image here'), file, { _tag: 'Attached', value: imageOf(alt(index)) }) }));
                return isUnchanged ? [] : [...removals, ...uploads];
            }),
        ).pipe(Effect.map(Array.flatten));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isDatum = Schema.is(WebStoreItem.fields.dataUsage.value);
const isInput = (role: string) => role === 'textbox' || role === 'combobox';
const decodeStatus = Schema.decodeUnknownOption(Schema.TemplateLiteralParser(['Status: ', Schema.String]));
const statusOf = (controls: readonly AccessibilityNode[]) => Array.findFirst(controls, ({ name }) => Option.map(decodeStatus(name), ([, status]) => status));
const imageOf = (alt: string) => `img[alt=${Formatter.formatJson(alt)}]`;

const pixels = Effect.fnUntraced(function* (bytes: ArrayBuffer | Uint8Array, source: string) {
    const { default: sharp } = yield* ExtensionError.call('sharp', () => import('sharp'), { _tag: 'Unavailable' });
    return yield* ExtensionError.call(source, () => sharp(bytes).ensureAlpha().raw().toBuffer({ resolveWithObject: true }), { _tag: 'Undecodable' });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { WebStoreDashboard };
