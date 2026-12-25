import { runMain } from '@effect/platform-browser/BrowserRuntime';
import { layer } from '@effect/platform-browser/BrowserWorkerRunner';
import { CodeHighlighter } from '@rasm/web-ui/code/highlighter';
import { Layer } from 'effect';
import { RpcServer } from 'effect/rpc';
import { grammars } from '#/code/grammars';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(CodeHighlighter.serve.pipe(Layer.provide([CodeHighlighter.layer({ grammars }), RpcServer.layerProtocolWorkerRunner]), Layer.provide(layer), Layer.launch));
