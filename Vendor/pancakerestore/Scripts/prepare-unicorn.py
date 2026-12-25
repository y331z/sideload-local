#!/usr/bin/env python3
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
old = "#if defined(__APPLE__) && defined(HAVE_PTHREAD_JIT_PROTECT)"
new = "#if !defined(CONFIG_TCG_INTERPRETER) && defined(__APPLE__) && defined(HAVE_PTHREAD_JIT_PROTECT)"
expected = {
    "uc.c": 1,
    "qemu/include/tcg/tcg-apple-jit.h": 2,
    "qemu/accel/tcg/translate-all.c": 1,
}

for name, count in expected.items():
    path = root / name
    source = path.read_text()
    if source.count(new) == count:
        continue
    if source.count(old) != count:
        raise SystemExit(f"prepare-unicorn: unexpected source in {name}")
    path.write_text(source.replace(old, new))

print("Unicorn TCI source prepared")
