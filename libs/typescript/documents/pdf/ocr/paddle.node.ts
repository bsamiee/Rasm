import { Recognizer } from '#/ocr/recognizer';

// --- [COMPOSITION] ---------------------------------------------------------------------

const RecognizerPaddle = Recognizer.layerPaddle(() => import('ppu-paddle-ocr'));

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecognizerPaddle };
