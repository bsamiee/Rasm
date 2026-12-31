# [NO_DROPPED_TRACER_LOGGER]

`taraz/no-dropped-tracer-logger` reports a logger list that replaces the tracer logger of a traced program.

## [01]-[REASON]

In a layer that composes logging and tracing, a replacement list of console loggers drops `Logger.tracerLogger`. Add `Logger.tracerLogger` to the list or merge the console loggers with existing loggers to preserve span events.

## [02]-[REFUSED]

```ts
import { OtelTracer } from '@effect/opentelemetry';
import { Layer, Logger } from 'effect';

Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson]));
```

## [03]-[ACCEPTED]

```ts
import { OtelTracer } from '@effect/opentelemetry';
import { Layer, Logger } from 'effect';

Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson, Logger.tracerLogger]));
Layer.merge(OtelTracer.layerGlobal, Logger.layer([Logger.consoleJson], { mergeWithExisting: true }));
```

## [04]-[FIX]

Editors suggest `mergeWithExisting: true` for a `Logger.layer` call without options.
