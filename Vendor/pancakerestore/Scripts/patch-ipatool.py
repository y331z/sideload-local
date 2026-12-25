#!/usr/bin/env python3
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
unicorn = root / "internal/sap/unicorn"


def edit(path, old, new):
    source = path.read_text()
    if new in source:
        return
    if source.count(old) != 1:
        raise SystemExit(f"patch-ipatool: unexpected source in {path.relative_to(root)}; "
                         "the pinned ipatool commit may have changed")
    path.write_text(source.replace(old, new))


edit(unicorn / "library.go",
     "type library struct {\n\thandle uintptr\n\tclose  func() error\n}",
     "type library struct {\n\thandle uintptr\n\tclose  func() error\n"
     "\tlookup func(string) uintptr\n}")

edit(unicorn / "engine.go",
     "\tengine.register(library.handle)\n",
     "\tif library.lookup != nil {\n"
     "\t\tengine.registerStatic(library.lookup)\n"
     "\t} else {\n"
     "\t\tengine.register(library.handle)\n"
     "\t}\n")

ios = unicorn / "library_ios.go"
source = ios.read_text()
if not source.startswith("//go:build ios && !pancakerestore_static"):
    if not source.startswith("package unicorn"):
        raise SystemExit("patch-ipatool: unexpected header in library_ios.go")
    ios.write_text("//go:build ios && !pancakerestore_static\n\n" + source)

assets = root / "internal/sap/assets"

edit(assets / "http_range.go",
     "\t\tcount, readErr := io.ReadFull(response.Body, data[total:wanted])\n",
     "\t\tcount, readErr := io.ReadFull(response.Body, data[total:wanted])\n"
     "\t\treportDownloaded(int64(count))\n")

edit(assets / "assets.go",
     "\tl.installed = &bundle\n",
     "\tl.installed = &bundle\n"
     "\tassetsLoaded.Store(true)\n")

edit(root / "internal/store/backend.go",
     "\tif operation != \"authenticate\" {\n",
     "\tif operation != \"authenticate\" && operation != \"purchase\" {\n")

print("ipatool patched for PancakeRestore")
