# [PREFER_SERVICE_LAYER]

`taraz/prefer-service-layer` keeps local service construction on the layer that provides it.

## [01]-[REASON]

Service modules can own construction, dependencies and resource lifetime. The composition root selects layers. The rule follows local named factory imports used to build a service, including curried calls. Test doubles, external packages and ordinary factory calls remain available.

Host values can enter during assembly of a managed runtime. A nested factory still owns its own services. Test, fake, mock and stub layers that simply return the same live layer hide that a test uses real dependencies. Select the live layer explicitly when testing an integration.

## [02]-[REFUSED]

```ts
import { Layer } from 'effect';
import { Store, makeStore } from './store';

const live = Layer.merge(Layer.effect(Store, makeStore(config)), logging);
```

## [03]-[ACCEPTED]

```ts
import { Layer } from 'effect';
import { Store } from './store';

const live = Layer.merge(Store.layer(config), logging);
```
