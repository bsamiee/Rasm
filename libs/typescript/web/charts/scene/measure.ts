import type { ChartTextMeasurer } from '@tanstack/charts/types';
import { Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const measureText = (family: string): ChartTextMeasurer => {
    const surface = Option.fromNullOr(new OffscreenCanvas(1, 1).getContext('2d'));
    return (text, { fontSize, fontWeight = 400, anchor, baseline, direction }) =>
        Option.match(surface, {
            onNone: () => ({ x: 0, y: -fontSize, width: text.length * fontSize, height: fontSize }),
            onSome: (canvas) => {
                Object.assign(canvas, { font: `${fontWeight} ${fontSize}px ${family}`, direction, textAlign: anchor === 'middle' ? 'center' : anchor, textBaseline: baseline === 'auto' ? 'alphabetic' : baseline });
                const ink = canvas.measureText(text);
                return { x: -ink.actualBoundingBoxLeft, y: -ink.actualBoundingBoxAscent, width: ink.actualBoundingBoxLeft + ink.actualBoundingBoxRight, height: ink.actualBoundingBoxAscent + ink.actualBoundingBoxDescent };
            },
        });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { measureText };
