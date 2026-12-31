# [NO_COMPOSED_EVAL]

`taraz/no-composed-eval` reports text assembled where `eval` or `Function` runs it, and a string given to a timer.

## [01]-[REASON]

Values written into program text can become code. Constant text and text passed whole as a parameter inject no runtime values. Pass dynamic values as arguments to the created function.

`eval` and `Function` count regardless of how code reaches them (`globalThis.Function` or a constant holding either).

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
