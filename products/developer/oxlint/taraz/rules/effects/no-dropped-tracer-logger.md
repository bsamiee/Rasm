# [NO_DROPPED_TRACER_LOGGER]

`taraz/no-dropped-tracer-logger` reports a logger list that replaces the tracer logger of a traced program.

## [01]-[REASON]

`Logger.layer([...])` replaces every default logger, `Logger.tracerLogger` included, so in a module that sets up tracing (`NodeSdk.layer`) spans lose their log events. The list keeps `Logger.tracerLogger`, or `{ mergeWithExisting: true }` adds the loggers beside the defaults.

## [02]-[REFUSED]

```ts
import { NodeSdk } from '@effect/opentelemetry';
import { Logger } from 'effect';

NodeSdk.layer(config);
Logger.layer([Logger.consoleJson]);
```

## [03]-[ACCEPTED]

```ts
import { NodeSdk } from '@effect/opentelemetry';
import { Logger } from 'effect';

NodeSdk.layer(config);
Logger.layer([Logger.consoleJson, Logger.tracerLogger]);
Logger.layer([Logger.consoleJson], { mergeWithExisting: true });
```
