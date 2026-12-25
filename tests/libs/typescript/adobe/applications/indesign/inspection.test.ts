import { assert } from '@effect/vitest';
import { InDesign } from '@rasm/indesign/application';
import { InDesignInspection } from '@rasm/indesign/inspection';
import { Specifier } from '@rasm/object-model/specifier';
import { Array, Effect, Option, Result } from 'effect';
import { FakeInDesign } from '#/fake-indesign';

// --- [TESTS] ---------------------------------------------------------------------------

FakeInDesign.suite('InDesignInspection.read', (it) => {
    it.effect(
        'lists the asked slice of a collection with the named fields, and the size of the whole',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const swatches = ['Ink', 'Paper', 'Gold', 'Red'].map((name, index) => FakeInDesign.domObject('Swatch', `/document[0]/swatch[${index}]`, { name, label: `${name} label` }));
            Object.assign(app, { doScript: () => swatches });
            const inspection = yield* InDesignInspection.read(yield* Specifier.parse('/document[0]/swatch'), { fields: ['label'], offset: 1, limit: 2 });
            assert(inspection._tag === 'Items');
            assert.deepStrictEqual(
                [inspection.total, inspection.items.map(({ name, fields }) => [name, fields])],
                [
                    4,
                    [
                        [Option.some('Paper'), [{ name: 'label', value: Result.succeed('Paper label') }]],
                        [Option.some('Gold'), [{ name: 'label', value: Result.succeed('Gold label') }]],
                    ],
                ],
            );
        }),
    );

    it.effect(
        'lists a collection holding one member as a list, not as that member',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            Object.assign(app, { doScript: () => [FakeInDesign.domObject('Swatch', '/document[0]/swatch[0]', { name: 'Ink' })] });
            assert.include(yield* InDesignInspection.read(yield* Specifier.parse('/document[0]/swatch')), { _tag: 'Items', total: 1 });
        }),
    );

    it.effect(
        'answers the fields of one object beside its view, a refused field as its failure and a collection by its size',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const layer = FakeInDesign.domObject('Layer', '/document[0]/layer[0]', {
                name: 'Art',
                index: 0,
                visible: true,
                locked: false,
                printable: true,
                ignoreWrap: false,
                layerColor: 'LIGHT_BLUE',
                pageItems: { constructorName: 'PageItems', length: 3, everyItem: () => ({ toSpecifier: () => '/document[0]/layer[0]/pageItem' }) },
                get label(): string {
                    throw new Error('no label');
                },
            });
            Object.assign(app, { doScript: () => layer });
            const inspection = yield* InDesignInspection.read(yield* Specifier.parse('/document[0]/layer[0]'), { fields: ['pageItems', 'label'] });
            assert(inspection._tag === 'Object');
            assert.deepInclude(Option.getOrThrow(inspection.view), { _tag: 'Layer', locked: false, layerColor: 'LIGHT_BLUE' });
            assert.deepStrictEqual(inspection.collections, [{ name: 'pageItems', type: 'PageItems', specifier: Option.some('/document[0]/layer[0]/pageItem'), length: 3 }]);
            assert.deepStrictEqual(
                inspection.fields.map(({ name, value }) => [name, Result.isFailure(value)]),
                [['label', true]],
            );
        }),
    );

    it.effect(
        'measures each page of a spread and of the page itself in spread points, over the strokes that leave it',
        Effect.fnUntraced(function* () {
            const [{ app }, { AnchorPoint }] = yield* Effect.all([FakeInDesign, InDesign]);
            const place = (left: number, right: number) => ({
                resolve: ([anchor]: readonly [{ readonly equals: (other: unknown) => boolean }]) =>
                    [
                        [left, 0],
                        [right, 842],
                    ].slice(...(anchor.equals(AnchorPoint.TOP_LEFT_ANCHOR) ? [0, 1] : [1, 2])),
            });
            const pages = [FakeInDesign.domObject('Page', '/document[0]/page[0]', { documentOffset: 0, side: 'LEFT_HAND', ...place(-595, 0) }), FakeInDesign.domObject('Page', '/document[0]/page[1]', { documentOffset: 1, side: 'RIGHT_HAND', ...place(0, 595) })];
            const pageItems = { constructorName: 'PageItems', length: 0, everyItem: () => ({ toSpecifier: () => '/document[0]/spread[0]/pageItem' }) };
            const spread = FakeInDesign.domObject('Spread', '/document[0]/spread[0]', { index: 0, spreadHidden: false, showMasterItems: true, allowPageShuffle: true, pages: { ...FakeInDesign.collection(pages), constructorName: 'Pages' }, pageItems });
            Object.assign(app, { doScript: () => spread });
            const inspection = yield* InDesignInspection.read(yield* Specifier.parse('/document[0]/spread[0]'), { fields: ['index'] });
            assert(inspection._tag === 'Object');
            const view = Option.getOrThrow(inspection.view);
            assert(view._tag === 'Spread');
            assert.deepStrictEqual(
                Array.map(view.pages, ({ side, extent }) => [side, extent]),
                [
                    ['LEFT_HAND', { top: 0, left: -595, bottom: 842, right: 0 }],
                    ['RIGHT_HAND', { top: 0, left: 0, bottom: 842, right: 595 }],
                ],
            );
        }),
    );

    it.effect(
        'reads the shape of a table with its cells, and its summary only where InDesign has one',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const shape = { bodyRowCount: 2, headerRowCount: 1, footerRowCount: 0, columnCount: 2, contents: ['Lot', 'Area', '7', '120 m²', '9', '88 m²'] };
            const style = FakeInDesign.domObject('TableStyle', '/document[0]/tableStyle[1]', { name: 'Schedule' });
            const readTable = Effect.fnUntraced(function* (fields: object) {
                Object.assign(app, { doScript: () => FakeInDesign.domObject('Table', '/document[0]/story[0]/table[0]', { ...shape, appliedTableStyle: style, ...fields }) });
                const inspection = yield* InDesignInspection.read(yield* Specifier.parse('/document[0]/story[0]/table[0]'), { fields: ['columnCount'] });
                assert(inspection._tag === 'Object');
                return Option.getOrThrow(inspection.view);
            });
            const older = yield* readTable({});
            assert(older._tag === 'Table');
            assert.deepInclude(older, { ...shape, tableSummary: Option.none() });
            assert.deepStrictEqual(older.appliedTableStyle.name, Option.some('Schedule'));
            assert.deepInclude(yield* readTable({ tableSummary: 'Lots by area' }), { tableSummary: Option.some('Lots by area') });
        }),
    );

    it.effect(
        'fails where InDesign refuses a part of the open document, in place of showing none open',
        Effect.fnUntraced(function* () {
            const { app } = yield* FakeInDesign;
            const document = FakeInDesign.domObject('Document', '/document[0]', {
                createTOC: () => undefined,
                saved: false,
                modified: true,
                windows: [],
                get stories(): never {
                    throw new Error('stories refused');
                },
            });
            Object.assign(app, {
                ...FakeInDesign.domObject('Application', '/', { menuActions: {}, version: '22.0' }),
                panels: FakeInDesign.collection([]),
                toolBoxTools: { currentTool: 'SELECTION_TOOL', currentToolName: 'Selection Tool', currentToolHint: '' },
                documents: { ...FakeInDesign.collection([document]), constructorName: 'Documents' },
                doScript: () => app,
            });
            assert.include(yield* Effect.flip(InDesignInspection.read(yield* Specifier.parse('/'), { fields: ['version'] })), { _tag: 'ObjectModelError', subject: '/document[0] oversetStories' });
        }),
    );
});
