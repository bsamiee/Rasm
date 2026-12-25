# [PREFER_SERVICE_LAYER]

`taraz/prefer-service-layer` keeps local service construction on the layer that provides it.

## [01]-[REASON]

Service modules can own construction, dependencies and resource lifetime. The composition root selects layers. The rule follows local named factory imports used to build a service, including curried calls. Test doubles, external packages and ordinary factory calls remain available.

Host values can enter during assembly of a managed runtime. A nested factory still owns its own services. A static layer returning another static layer of its class, such as a test layer returning the live one, hides which dependencies a reader gets. Select the owning layer explicitly.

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
