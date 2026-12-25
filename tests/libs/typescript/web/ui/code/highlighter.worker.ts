import { runMain } from '@effect/platform-browser/BrowserRuntime';
import { layer } from '@effect/platform-browser/BrowserWorkerRunner';
import { CodeHighlighter } from '@rasm/web-ui/code/highlighter';
import { Layer } from 'effect';
import { RpcServer } from 'effect/rpc';

// --- [ENTRY_POINTS] --------------------------------------------------------------------

runMain(CodeHighlighter.serve.pipe(Layer.provide([CodeHighlighter.layer({ grammars: { css: () => import('@shikijs/langs/css'), typescript: () => import('@shikijs/langs/typescript') } }), RpcServer.layerProtocolWorkerRunner]), Layer.provide(layer), Layer.launch));
