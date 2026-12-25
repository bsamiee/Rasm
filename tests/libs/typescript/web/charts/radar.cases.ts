import { chart } from '@rasm/web-charts/chart';
import { ChartTheme } from '@rasm/web-charts/theme';
import { Pattern } from '@rasm/web-effects/pattern';
import { angleGrid, polar, radialArea } from '@tanstack/charts/polar';
import { scaleBand } from '@tanstack/charts/scales/band';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { defineChart } from '@tanstack/charts/scene';
import { curveLinearClosed } from 'd3-shape';
import { Array, Schema } from 'effect';
import { Case } from 'effect/ui/testing';
import { examplePage } from '#/fixtures/example-page.browser';

// --- [TYPES] ---------------------------------------------------------------------------

const Marks = Schema.Array(Schema.Struct({ subject: Schema.String, pupil: Schema.String, points: Schema.Finite }));

// --- [FIXTURES] ------------------------------------------------------------------------

const RadarChart = chart({
    name: 'RadarChart',
    data: Marks,
    definition: (rows) =>
        defineChart({
            marks: [polar({ inset: 24, marks: [radialArea(rows, { angle: 'subject', radius: 'points', color: 'pupil', curve: curveLinearClosed })], guides: [angleGrid()], scales: { angle: { scale: () => scaleBand<string>() }, radius: { scale: scaleLinear } } })],
            scales: { x: null, y: null },
            focusRing: false,
        }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const RadarCases = Case.make(examplePage('Radar', Marks, RadarChart), {
    pupils: {
        props: {
            data: ['Art', 'Biology', 'Chemistry', 'Drama', 'English'].flatMap((subject, index) => [
                { subject, pupil: 'Ada', points: 60 + index * 8 },
                { subject, pupil: 'Lin', points: 90 - index * 9 },
            ]),
            label: 'Marks by subject',
            theme: ChartTheme.make({ patterns: Array.map([45, 135], (rotation) => Pattern.make({ cell: { width: 8, height: 8 }, mark: { _tag: 'Outline', data: 'M-4 0H4' }, stroke: { width: 2 }, rotation })) }),
        },
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { RadarCases };
