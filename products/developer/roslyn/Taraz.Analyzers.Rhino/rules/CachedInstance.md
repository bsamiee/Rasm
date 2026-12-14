# [TRZ2201]

Cached Eto instance disposed, read it without a release.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `CachedInstance`                 |
|  [02]   | Category | `Rhino.Eto`                      |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `CachedInstanceRule`             |
|  [05]   | Code fix | `RhinoCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Fonts, brushes, pens, cursors, and icons from `SystemFonts`, `Fonts`, `Brushes`, `Pens`, `Cursors`, and `SystemIcons` reach no `Dispose` call, `using`, or LanguageExt `use`, as Eto returns one cached instance to every caller.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` disposes the instance `{1}` caches for every caller, read it without a release
```
