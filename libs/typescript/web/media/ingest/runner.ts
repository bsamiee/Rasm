import { runMain } from '@effect/platform-browser/BrowserRuntime';
import { layer } from '@effect/platform-browser/BrowserWorkerRunner';
import { Layer } from 'effect';
import { RpcServer } from 'effect/rpc';
import { jsquash } from '#/ingest/jsquash';
import { probe } from '#/ingest/probe';
import { IngestWorker } from '#/ingest/worker';

// --- [COMPOSITION] ---------------------------------------------------------------------

runMain(RpcServer.layer(IngestWorker.Rpcs, { disableFatalDefects: true }).pipe(Layer.provide(IngestWorker.Rpcs.toLayer({ probe: ({ file, ...options }) => probe(file, options) })), Layer.provide([jsquash, RpcServer.layerProtocolWorkerRunner]), Layer.provide(layer), Layer.launch));
