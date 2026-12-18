# [DYNAMIC_LIBRARIES]

Covers Mach-O dynamic libraries loaded by an application or plug-in.

## [01]-[LINKING]

For a C-only export surface, generate exact symbol names from the public header and check what the linker actually exports. `image.o` is compiled with default visibility for its public definitions.

```bash
xcrun -sdk macosx clang -extract-api -x c-header -std=c23 --product-name=Image \
    -isysroot "${ xcrun --sdk macosx --show-sdk-path;}" "${PWD}/image.h" -o image-api.json
jq -r '.symbols[] | select(.kind.identifier == "c.func" and (.identifier.precise | startswith("c:@F@"))) | "_" + .names.title' image-api.json | sort -u > image.exports
xcrun -sdk macosx clang++ -dynamiclib image.o -Wl,-install_name,@rpath/libimage.dylib \
    -Wl,-exported_symbols_list,image.exports -o libimage.dylib
nm -gjU libimage.dylib | sort -u | diff -u image.exports -
```

- Use exact names to diagnose missing definitions. An unmatched wildcard can link successfully, and an export list cannot promote a hidden definition
- `c:@F@` identifiers mark external functions, leaving `static` and `static inline` helpers out of the list
- Use `-Wl,-ObjC` when Objective-C categories must load from archives, or `-Wl,-force_load,<archive>` for unreferenced registrations

## [02]-[LOADING]

- Set the install name to `@rpath/...` and add a runpath relative to `@loader_path` when a client locates its dependency relative to itself
- `@loader_path` names the folder of the image holding the reference, a plug-in or nested dylib included
- Inspect install names with `otool -L` and compare the paths actually loaded. A shared install name can resolve to one image
- Balance `dlopen` with `dlclose`. Opening an already loaded file adds a reference to the image
- `dlclose` never unloads an image the executable links, one in the shared cache, or one with thread-local variables or Objective-C classes
- Give incompatible libraries distinct install names. Hide private symbols since weak definitions can coalesce across images
- Inspect a linked dependency's current version against the recorded compatibility requirement. A `dlopen` client negotiates compatibility itself

## [03]-[SIGNING]

- Edit install names before final code signing, since `install_name_tool` invalidates existing signatures
- Pass absolute paths or explicit dyld path tokens to resolve bundled dependencies independently of the host working directory
- Library Validation accepts Apple-signed code and libraries signed by the host's team. Inspect host entitlements and dyld diagnostics

## [04]-[HOSTS]

Inspect `dlerror()` immediately after a failed `dlopen`. A default termination handler or a trap can end the host process. Read the crash report and signal to distinguish a compiler-generated trap, `abort`, and an uncaught exception.
