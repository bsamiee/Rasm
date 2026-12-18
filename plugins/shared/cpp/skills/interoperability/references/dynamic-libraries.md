# [DYNAMIC_LIBRARIES]

Covers Mach-O dynamic libraries loaded by an application or plug-in.

## [01]-[LINKING]

- Derive an exact export list from external definitions declared in the package's public headers. Filter symbol graphs by declaration origin and linkage so included SDK functions and inline helpers stay private
- Give intended exports linkable visibility on their definitions. Export lists narrow the eligible symbol set and cannot promote hidden definitions. Mach-O C symbol names in the linker list carry a leading underscore
- Use `-Wl,-ObjC` when Objective-C categories must load from archives, or `-Wl,-force_load,<archive>` for unreferenced registrations

## [02]-[LOADING]

- Set the install name to `@rpath/...` and give the loading image an appropriate runpath. `@loader_path` is relative to the Mach-O image containing the reference, including a plug-in or nested dylib
- Resolve a plug-in's bundled entry image by absolute path. Inspect its dependencies with `otool -L` and identify the runtime image separately because an install name records a dependency request
- Keep the `dlopen` handle live through the last call, callback, destructor and object release whose code resides in the image. Balance each successful open with a close after quiescence. Design reload around an explicit session lifecycle because dyld can retain an image after close
- Give incompatible libraries distinct install names. Hide private symbols since weak definitions can coalesce across images. A `dlopen` client negotiates the ABI before casting or calling other symbols

## [03]-[SIGNING]

- Edit install names before final code signing, since `install_name_tool` invalidates existing signatures
- Pass absolute paths or explicit dyld path tokens to resolve bundled dependencies independently of the host working directory
- Library Validation accepts Apple-signed code and libraries signed by the host's team. Inspect host entitlements and dyld diagnostics

## [04]-[HOSTS]

Inspect `dlerror()` immediately after a failed `dlopen`. A default termination handler or a trap can end the host process. Read the crash report and signal to distinguish a compiler-generated trap, `abort`, and an uncaught exception.
