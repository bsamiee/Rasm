# [TRZ3115]

Raster handed over through an encoded image, copy the pixels.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `EncodedHandoff`                 |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `EncodedHandoffRule`             |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Copy pixels between rasters when decoding a local PNG encode. The producer must select PNG explicitly, including through SkiaSharp's PNG options. A lossy round trip can change the pixels, and parameterless `SKImage.Encode()` can reuse the image's original encoded data. The PNG write must reach the decoder on the same stream without another write replacing its contents.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` decodes pixels `{1}` encoded in the same code, copy the pixels between the rasters
```
