import { serveIngest } from '#/ingest/serve';
import { WasmEncoders } from '#/ingest/wasm-encoders';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

serveIngest(WasmEncoders.layer);
