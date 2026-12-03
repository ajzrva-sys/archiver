#!/usr/bin/env python3
"""Create only an explicitly chosen new synthetic corpus; never read user input."""
import hashlib
import json
import pathlib
import sys
import time

root = pathlib.Path(sys.argv[1])
if root.exists():
    raise SystemExit('Refusing to replace an existing path')
root.mkdir(parents=True)
start = time.monotonic()
MiB = 1024 * 1024
# Mix sparse-friendly zeros, text/records, binary patterns and many small files.
# Bytes are deterministic and deliberately compressible; this measures large-byte
# engine flow and is not qualification against a user's unknown data mixture.
text = (b'2026-10-22T00:00:00Z SYNTHETIC event=archive request=0000000001 status=ok payload=ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\n' * 10000)[:MiB]
text = (text * (MiB // len(text) + 1))[:MiB]
binary = (bytes(range(256)) * (MiB // 256))
blocks = {'zeros': bytes(MiB), 'text': text, 'binary-pattern': binary}
entries = []

def create(name, size, kind):
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256()
    remaining = size
    with path.open('xb') as f:
        block = blocks[kind]
        while remaining:
            chunk = block[:min(len(block), remaining)]
            f.write(chunk)
            digest.update(chunk)
            remaining -= len(chunk)
    entries.append({'path': name, 'bytes': size, 'sha256': digest.hexdigest(), 'kind': kind})

for i in range(4):
    create(f'large/zero-{i}.bin', 2_000_000_000, 'zeros')
for i in range(4):
    create(f'large/log-{i}.txt', 2_000_000_000, 'text')
for i in range(32):
    create(f'medium/pattern-{i:03d}.bin', 128_000_000, 'binary-pattern')
remaining = 22_000_000_000 - sum(e['bytes'] for e in entries)
for i in range(8192):
    size = remaining // (8192 - i)
    create(f'small/group-{i // 128:03d}/item-{i:05d}.txt', size, 'text')
    remaining -= size
manifest = {'schema': 1, 'root': str(root.resolve()), 'total_bytes': sum(e['bytes'] for e in entries),
            'file_count': len(entries), 'created_seconds': time.monotonic() - start,
            'synthetic_only': True, 'representativeness': 'Highly compressible deterministic mixed-size corpus; user data untouched',
            'files': entries}
root.parent.joinpath('corpus-manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
print(json.dumps({k:v for k,v in manifest.items() if k != 'files'}), flush=True)
