# [PREFER_SERVICE_LAYER]

`taraz/prefer-service-layer` keeps local service construction on the layer that provides it.

## [01]-[REASON]

Service modules can own construction, dependencies, and resource lifetime. Composition roots select layers. Checks follow local named factory imports used to build a service, including curried calls. Test doubles, external packages, and ordinary factory calls remain available.

Host values can enter during assembly of a managed runtime. Nested factories own their own services. Static layers returning another static layer of their class (a test layer returning the live layer) hide which dependencies callers receive. Select the owning layer explicitly.

## [02]-[REFUSED]

```ts
import { Layer } from 'effect';
import { Store, makeStore } from './store';

const live = Layer.merge(Layer.effect(Store, makeStore(config)), logging);
```

## [03]-[ACCEPTED]

```ts
import { Context, Layer } from 'effect';

class Store extends Context.Service<Store>()('Store', { make }) {
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide(Database.layer));
}

const live = Layer.merge(Store.layer, logging);
```
