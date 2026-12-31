# [NO_IMMEDIATELY_CLOSED_FORK]

`taraz/no-immediately-closed-fork` reports a deferred `Effect.forkScoped` whose scope closes immediately after it yields a fiber.

## [01]-[REASON]

Closing a scope interrupts its fibers and waits for their finalizers. Deferred forks can be interrupted before their first step. Run the task directly or place the scope around the work that needs the fiber.

## [02]-[REFUSED]

```ts
Effect.scoped(Effect.forkScoped(task));
```

## [03]-[ACCEPTED]

```ts
Effect.scoped(task);
Effect.scoped(Effect.flatMap(Effect.forkScoped(task), Fiber.join));
```
