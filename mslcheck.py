#!/usr/bin/env python3
"""The Metal sources this app compiles on the phone (newLibraryWithSource:), checked by Xcode's Metal compiler first.

Every `static NSString *const NAME = @"..." "...";` of the .m files whose text includes <metal_stdlib>, and every such string inside
a function that is a whole source (one that starts with #include and has no % in it), is taken out --
its C string literals joined, the comments between them skipped -- written to OUT/FILE.NAME.metal and compiled for
iOS 16 (-std=metal3.0, the language an iOS 16 device compiles such a source in). A source that does not compile here
would fail on the phone too, and the Pixels tab's one source takes the whole tab with it. Exit 1 if any fails.

In a .m file, /* mslcheck: std=metal4.0 ios=26.0 */ right before a source has that one compiled so (the test asks for a
newer language, or is left out on an older system), and /* mslcheck: A + B */ anywhere compiles two of them put together,
as a test does with stringByAppendingString:. /* mslcheck: %@=uint */ before a source is what its %@ stands for.
    python3 -I mslcheck.py [OUT]        (macOS with Xcode; OUT defaults to build/msl)
"""
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
START = re.compile(r'static\s+NSString\s*\*\s*const\s+(\w+)\s*=\s*@')
INSIDE = re.compile(r'\n\t+(?:static )?NSString \*(?:const )?(\w+)\s*=\s*@(?=\s*"#include)')
LANGUAGE = re.compile(r'/\* mslcheck: std=(\S+) ios=(\S+) \*/\s*$')
PIECE = re.compile(r'/\* mslcheck: %@=(\w+) \*/\s*$')
TOGETHER = re.compile(r'/\* mslcheck: (\w+(?: \+ \w+)+) \*/')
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
        pieces, todo = {}, []
        for m in START.finditer(text):
            source = literals(text, m.end())
            if source is None:
                continue
            piece = PIECE.search(text, max(0, m.start() - 80), m.start())
            if piece:
                source = source.replace('%@', piece.group(1)).replace('%%', '%')    # as stringWithFormat: makes it
            pieces[m.group(1)] = source
            if 'metal_stdlib' in source:
                asked = LANGUAGE.search(text, max(0, m.start() - 80), m.start())
                todo.append((m.group(1), source, *(asked.groups() if asked else ('metal3.0', '16.0'))))
        # (a source written inside a function: known by its line, and only when it is whole)
        for m in INSIDE.finditer(text):
            source = literals(text, m.end())
            if source and 'metal_stdlib' in source and '%' not in source.replace('%%', ''):
                asked = LANGUAGE.search(text, max(0, m.start() - 80), m.start())
                line = text.count('\n', 0, m.end()) + 1
                todo.append(('%s.%d' % (m.group(1), line), source.replace('%%', '%'), *(asked.groups() if asked else ('metal3.0', '16.0'))))
        for m in TOGETHER.finditer(text):
            names = m.group(1).split(' + ')
            for piece in names:             # (a piece alone need not be a whole source)
                todo = [entry for entry in todo if entry[0] != piece]
            if any(piece not in pieces for piece in names):
                print('mslcheck: %s %s: FAILED, no such source' % (name, m.group(1)))
                failed += 1
                continue
            todo.append(('.'.join(names), ''.join(pieces[piece] for piece in names), 'metal3.0', '16.0'))
        for title, source, std, ios in todo:
            count += 1
            path = os.path.join(out, '%s.%s.metal' % (name[:-2], title))
            with open(path, 'w', encoding='utf-8') as f:
                f.write(source)
            r = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metal', '-std=' + std, '-mios-version-min=' + ios, '-c',
                                path, '-o', path[:-len('.metal')] + '.air'], capture_output=True, text=True)
            print('mslcheck: %s %s: %s' % (name, title, 'ok' if r.returncode == 0 else 'FAILED'))
            if r.stderr.strip():
                print(r.stderr.rstrip())
            failed += r.returncode != 0
    print('mslcheck: %d sources, %d failed' % (count, failed))
    return 1 if failed or count == 0 else 0


if __name__ == '__main__':
    sys.exit(main())
