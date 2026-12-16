# [TRZ3115]

Raster handed over through an encoded image, copy the pixels.

`CopyTo` and `CopyToAsync` can replace the encoded bytes in their destination. A later decode of that destination cannot rely on the earlier PNG write alone.

## [01]-[REPORTS]

```csharp
SKImage? copy = SKImage.FromEncodedData(image.Encode(SKEncodedImageFormat.Png, 100));
```

## [02]-[KEEPS]

```csharp
image.Encode(SKEncodedImageFormat.Png, 100).SaveTo(file);
SKImage? loaded = SKImage.FromEncodedData(other);
```
