# [NO_COMPOSED_EVAL]

`taraz/no-composed-eval` reports text that is put together where `eval` or `Function` runs it, and a string given to a timer.

## [01]-[REASON]

A value written into program text can become code. Text that is constant, or that arrives whole as a parameter of the function running it, holds no such value: running it is what the function is for. Pass values as arguments of the function the text makes.

`eval` and `Function` count however they are reached, as `globalThis.Function` and as a constant holding either.

## [02]-[REFUSED]

```ts
const read = (name: string) => new Function(`return settings.${name}`)();
setTimeout('refresh()', 100);
```

## [03]-[ACCEPTED]

```ts
const evaluate = (code: string): unknown => Reflect.apply(new Function(code), undefined, []);
const read = (name: string): unknown => Reflect.apply(new Function('settings', 'name', 'return settings[name]'), undefined, [settings, name]);
setTimeout(refresh, 100);
```
