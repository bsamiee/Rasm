import { assert, it } from '@effect/vitest';
import { Hierarchy } from '@rasm/web-charts/hierarchy';
import { nestedTreemap } from '@rasm/web-charts/nested-treemap';
import { ChartTheme } from '@rasm/web-charts/theme';
import { findNearestPoint } from '@tanstack/charts/scene';
import { Array, Schema } from 'effect';
import { compileScene } from '#/fixtures/compile-scene';

// --- [FIXTURES] ------------------------------------------------------------------------

const Leaf = Schema.Struct({ folder: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 3 })), letters: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 18 })), size: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 500 })) });

const tree = (rows: readonly { readonly path: string; readonly size: number }[], { root, levels = Infinity }: { readonly root?: string; readonly levels?: number } = {}) => nestedTreemap(Hierarchy.of(rows, { path: ({ path }) => path, value: 'size' }).open(root), { theme: ChartTheme.make({}), levels });

const boxesOf = ({ leaves }: ReturnType<typeof compileScene>) => new Map(leaves.flatMap(({ node }) => (node.kind === 'rect' ? [[node.key, node] as const] : [])));

const files = [
    { path: 'app/home', size: 60 },
    { path: 'app/editor', size: 90 },
    { path: 'vendor/dom', size: 130 },
    { path: 'vendor/charts/marks', size: 50 },
    { path: 'vendor/charts/scales', size: 40 },
    { path: 'icons', size: 20 },
];

// --- [TESTS] ---------------------------------------------------------------------------

it.prop('keeps each box in its branch and each name whole in its own box', { rows: Schema.Array(Leaf).check(Schema.isBetweenLength(1, 24)) }, ({ rows }) => {
    const compiled = compileScene(tree(rows.map(({ folder, letters, size }, index) => ({ path: `folder ${folder}/${index}${'n'.repeat(letters)}`, size }))), { width: 520, height: 340 });
    const boxes = boxesOf(compiled);
    const labels = compiled.leaves.flatMap(({ node }) => (node.kind === 'label' && node.pointOwner !== undefined ? [{ key: node.pointOwner.key, x: node.x, y: node.y, right: node.x + node.text.length * 7.2, bottom: node.y + 12 }] : []));

    compiled.scene.points
        .filter(({ key }) => boxes.has(key))
        .forEach(({ key, datum }) => {
            const own = boxes.get(key);
            const parent = boxes.get(`treemap-0:${datum.parent?.data.id}`);
            assert.isTrue(own !== undefined && (parent === undefined || (own.x >= parent.x && own.y >= parent.y && own.x + own.width <= parent.x + parent.width && own.y + own.height <= parent.y + parent.height)));
        });
    labels.forEach(({ key, x, y, right, bottom }) => {
        const box = boxes.get(key);
        assert.isTrue(box !== undefined && x >= box.x && y >= box.y && right <= box.x + box.width + 1e-6 && bottom <= box.y + box.height + 1e-6);
    });
});

it('reads a branch on its strip and a file on its tile', () => {
    const { scene } = compileScene(tree(files), { width: 640, height: 400 });

    assert.deepStrictEqual(
        scene.points.map(({ x, y }) => findNearestPoint(scene, x, y, 0)?.xValue),
        scene.points.map(({ xValue }) => xValue),
    );
    assert.deepStrictEqual(
        Array.map(scene.points.slice(0, 2), ({ xValue, yValue }) => [xValue, yValue]),
        [
            ['vendor', 220],
            ['app', 150],
        ],
    );
});

it('opens a branch over the whole plot in the color it had among the others', () => {
    const size = { width: 640, height: 400 };
    const closed = compileScene(tree(files, { levels: 1 }), size);
    const opened = compileScene(tree(files, { root: '/vendor', levels: 1 }), size);
    const colorOf = (id: string) => closed.scene.points.find(({ datum }) => datum.data.id === id)?.color;

    assert.deepStrictEqual(
        Array.map(closed.scene.points, ({ xValue }) => xValue),
        ['vendor', 'app', 'icons'],
    );
    assert.deepStrictEqual(
        Array.map(opened.scene.points, ({ xValue, color }) => [xValue, color]),
        [
            ['dom', colorOf('/vendor')],
            ['charts', colorOf('/vendor')],
        ],
    );
    assert.notStrictEqual(colorOf('/vendor'), colorOf('/app'));
});

it.each([
    { opened: 'the one file there is', mark: tree([{ path: 'icons', size: 20 }]) },
    { opened: 'a file opened by itself', mark: tree(files, { root: '/icons' }) },
])('fills the plot with $opened', ({ mark }) => {
    const compiled = compileScene(mark, { width: 640, height: 400 });
    const { scene, names } = compiled;

    assert.deepStrictEqual(
        Array.map(scene.points, ({ xValue, yValue }) => [xValue, yValue]),
        [['icons', 20]],
    );
    assert.deepStrictEqual(
        [...boxesOf(compiled).values()].map(({ width, height }) => [width, height]),
        [[640, 400]],
    );
    assert.strictEqual(names[0]?.text, 'icons');
});

it('gives no room to an amount below zero, and none of the room of others', () => {
    const { scene } = compileScene(
        tree([
            { path: 'app/home', size: 60 },
            { path: 'app/refunds', size: -20 },
            { path: 'icons', size: 40 },
        ]),
        { width: 640, height: 400 },
    );

    assert.deepStrictEqual(
        Array.map(scene.points, ({ xValue, yValue }) => [xValue, yValue]),
        [
            ['app', 40],
            ['icons', 40],
            ['app / home', 60],
            ['app / refunds', -20],
        ],
    );
});
