import { PaddleEngine } from '#/ocr/paddle-engine';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Paddle = { layer: PaddleEngine.layer(() => import('ppu-paddle-ocr/web')) } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Paddle };
