import type { constants } from 'adobe:photoshop';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

vi.mock<unknown>(import('adobe:photoshop'), () => {
    const forward = (section: string) => new Proxy({}, { get: (_held, member): unknown => Reflect.get(Reflect.get(globalThis.require('photoshop'), section), member) });
    return {
        constants: {
            DialogModes: { ERROR: 'silent' },
            SelectionType: { REPLACE: 'set', EXTEND: 'addTo', DIMINISH: 'subtractFrom', INTERSECT: 'intersectWith' },
            ToolType: { BRUSH: 'paintbrushTool', PENCIL: 'pencilTool' },
            ShapeOperation: { SHAPEXOR: 'xor' },
            PointKind: { CORNERPOINT: 'cornerPoint' },
        } as const satisfies { readonly [Kind in keyof typeof constants]?: { readonly [Member in keyof (typeof constants)[Kind]]?: string } },
        app: forward('app'),
        action: forward('action'),
        core: forward('core'),
    };
});
