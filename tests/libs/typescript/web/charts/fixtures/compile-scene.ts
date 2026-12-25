import { ChartTheme } from '@rasm/web-charts/theme';
import { createChartScene, defineChart } from '@tanstack/charts/scene';
import type { ChartMark, ChartValue, SceneLabel, SceneNode } from '@tanstack/charts/types';

// --- [OPERATIONS] ----------------------------------------------------------------------

const widthOf = (text: string, fontSize: number) => [...text].length * fontSize * 0.6;

const leavesOf = (nodes: readonly SceneNode[], dx = 0, dy = 0): readonly { readonly node: SceneNode; readonly dx: number; readonly dy: number }[] => nodes.flatMap((node) => (node.kind === 'group' ? leavesOf(node.children, dx + (node.translateX ?? 0), dy + (node.translateY ?? 0)) : [{ node, dx, dy }]));

const boxOf = ({ x, y, text, fontSize = 0, anchor = 'start', baseline = 'auto' }: SceneLabel) => {
    const width = widthOf(text, fontSize);
    const left = x - { start: 0, middle: width / 2, end: width }[anchor];
    const top = y - { auto: fontSize, middle: fontSize / 2, hanging: 0 }[baseline];
    return { text, left, right: left + width, top, bottom: top + fontSize };
};

const compileScene = <D, X extends ChartValue, Y extends ChartValue>(mark: ChartMark<D, X, Y, never, never>, size: { readonly width: number; readonly height: number }, direction: 'ltr' | 'rtl' = 'ltr') => {
    const definition = defineChart({ marks: [mark], scales: { x: null, y: null } });
    const scene = createChartScene(definition, size, {
        typography: { direction },
        measureText: (text, { fontSize, anchor, baseline }) => ({ x: { start: 0, middle: -0.5, end: -1 }[anchor] * widthOf(text, fontSize), y: { auto: -1, middle: -0.5, hanging: 0 }[baseline] * fontSize, width: widthOf(text, fontSize), height: fontSize }),
    });
    const leaves = leavesOf(scene.nodes);
    return { definition, scene, leaves, names: leaves.flatMap(({ node }) => (node.kind === 'label' && node.text !== '' ? [{ ...boxOf(node), rotate: node.rotate ?? 0 }] : [])) };
};

const overlaps = (one: Omit<ReturnType<typeof boxOf>, 'text'>, other: Omit<ReturnType<typeof boxOf>, 'text'>, slack = 1e-6) => one.left < other.right - slack && other.left < one.right - slack && one.top < other.bottom - slack && other.top < one.bottom - slack;

// --- [COMPOSITION] ---------------------------------------------------------------------

const theme = ChartTheme.make({});

// --- [EXPORTS] -------------------------------------------------------------------------

export { compileScene, overlaps, theme };
