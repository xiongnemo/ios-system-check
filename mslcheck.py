#!/usr/bin/env python3
"""The Metal sources this app compiles on the phone (newLibraryWithSource:), checked by Xcode's Metal compiler first.

Every `static NSString *const NAME = @"..." "...";` of the .m files whose text includes <metal_stdlib> is taken out --
its C string literals joined, the comments between them skipped -- written to OUT/FILE.NAME.metal and compiled for
iOS 16 (-std=metal3.0, the language an iOS 16 device compiles such a source in). A source that does not compile here
would fail on the phone too, and the Pixels tab's one source takes the whole tab with it. Exit 1 if any fails.
    python3 -I mslcheck.py [OUT]        (macOS with Xcode; OUT defaults to build/msl)
"""
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
START = re.compile(r'static\s+NSString\s*\*\s*const\s+(\w+)\s*=\s*@')
ESCAPES = {'n': '\n', 't': '\t', 'r': '\r', '0': '\0', '"': '"', "'": "'", '\\': '\\'}


def literals(text, i):
    """The C string literals from text[i] on, joined, up to the ';' after them; None if anything else comes first"""
    out = []
    while i < len(text):
        if text[i].isspace():
            i += 1
        elif text.startswith('/*', i):
            i = text.index('*/', i) + 2
        elif text.startswith('//', i):
            i = text.index('\n', i)
        elif text[i] == '"':
            i += 1
            while text[i] != '"':
                if text[i] == '\\':
                    out.append(ESCAPES.get(text[i + 1], text[i + 1]))
                    i += 2
                else:
                    out.append(text[i])
                    i += 1
            i += 1
        elif text[i] == ';':
            return ''.join(out)
        else:
            return None
    return None


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, 'build', 'msl')
    os.makedirs(out, exist_ok=True)
    count = failed = 0
    for name in sorted(os.listdir(HERE)):
        if not name.endswith('.m'):
            continue
        with open(os.path.join(HERE, name), encoding='utf-8') as f:
            text = f.read()
        for m in START.finditer(text):
            source = literals(text, m.end())
            if source is None or 'metal_stdlib' not in source:
                continue
            count += 1
            path = os.path.join(out, '%s.%s.metal' % (name[:-2], m.group(1)))
            with open(path, 'w', encoding='utf-8') as f:
                f.write(source)
            r = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metal', '-std=metal3.0', '-mios-version-min=16.0', '-c',
                                path, '-o', path[:-len('.metal')] + '.air'], capture_output=True, text=True)
            print('mslcheck: %s %s: %s' % (name, m.group(1), 'ok' if r.returncode == 0 else 'FAILED'))
            if r.stderr.strip():
                print(r.stderr.rstrip())
            failed += r.returncode != 0
    print('mslcheck: %d sources, %d failed' % (count, failed))
    return 1 if failed or count == 0 else 0


if __name__ == '__main__':
    sys.exit(main())
