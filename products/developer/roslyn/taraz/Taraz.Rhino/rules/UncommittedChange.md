# [TRZ2033]

Documents receive attribute or geometry edits when the object commits or its table receives its edited value. User string setters and removers write through immediately. Values detached with `EnsurePrivateCopy` can be edited independently. Helpers can commit an object they receive.

Textures read from a material become private copies on their first edit. Pass an edited texture to its setter on the material.

## [01]-[REPORTS]

```csharp
RhinoObject found = doc.Objects.FindId(id);
found.Attributes.LayerIndex = 2;

Texture texture = material.GetTexture(TextureType.Bitmap);
texture.Enabled = false;
```

## [02]-[KEEPS]

```csharp
RhinoObject found = doc.Objects.FindId(id);
found.Attributes.LayerIndex = 2;
found.CommitChanges();

doc.Objects.FindId(id).Attributes.SetUserString("Label", label);

Texture texture = material.GetTexture(TextureType.Bitmap);
texture.Enabled = false;
material.SetTexture(texture, TextureType.Bitmap);
```
