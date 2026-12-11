#!/usr/bin/env python3
"""把 .dfpwm 切成小段，並產生 manifest.lua 給 tape_flash.lua 使用。

用法：python3 tools/split_dfpwm.py <檔案.dfpwm> <資料夾名> [--name=曲名] [--part=65536]
輸出：songs/<資料夾名>/001.dfpwm ... 與 manifest.lua
"""
import os
import sys


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    opts = dict(a[2:].split("=", 1) for a in sys.argv[1:] if a.startswith("--") and "=" in a)
    if len(args) != 2:
        sys.exit(__doc__)
    src, folder = args
    part_size = int(opts.get("part", 65536))
    name = opts.get("name") or folder.replace("_", " ")

    root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "songs", folder)
    os.makedirs(root, exist_ok=True)
    for old in os.listdir(root):
        os.remove(os.path.join(root, old))

    parts = []
    with open(src, "rb") as f:
        n = 0
        while True:
            data = f.read(part_size)
            if not data:
                break
            n += 1
            fname = "%03d.dfpwm" % n
            with open(os.path.join(root, fname), "wb") as out:
                out.write(data)
            parts.append((fname, len(data)))

    total = sum(size for _, size in parts)
    with open(os.path.join(root, "manifest.lua"), "w", encoding="utf-8", newline="\n") as m:
        m.write("return {\n")
        m.write('  name = "%s",\n' % name.replace('"', '\\"'))
        m.write("  total = %d,\n" % total)
        m.write("  parts = {\n")
        for fname, size in parts:
            m.write('    { "%s", %d },\n' % (fname, size))
        m.write("  },\n}\n")
    print("%s：%d 段，共 %d 位元組" % (folder, len(parts), total))


if __name__ == "__main__":
    main()
