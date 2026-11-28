# File: kitty/config/kitty_hints.py
# Custom matcher for the hints kitten (alt+x), loaded via --customize-processing.
#
# This is the single place that decides what counts as a link for alt+x.
# kitty calls mark() with the visible screen text; each Mark carries:
#   index      -> hint number (kitty renumbers it, mirrored in final_index())
#   start, end -> span drawn on screen; the label is painted over its first characters
#   text       -> what is passed to --program (the clean link, independent of the span)
# The span is pulled left over spaces/punctuation so the label covers those instead of
# the link. Only when there is no room (line start, tightly packed links) does the label
# cover the first character(s) of the link.
# No handle_result() is defined, so kitty falls back to --program.
# Requires --alphabet, so label lengths here always match the labels kitty draws.
#
# Links are found by, in order of position on screen:
#   1. quoted file names: "…", '…' or `…` whose content contains a "/" or ends in a file
#      extension; spaces are allowed inside the quotes (e.g. "Screenshot From 1 2.png")
#   2. URLs with any scheme
#   3. paths containing a "/" (unquoted, so they end at the first space)
import re

LINK = re.compile(
    r'(?<!\w)(?P<quote>["\'`])(?P<quoted>[^"\'`\n]+)(?P=quote)(?!\w)'  # quoted name, checked by is_quoted_file()
    r'|(?<![\w.~/-])(?:'
    r'[a-zA-Z][a-zA-Z0-9+.-]*://[^\s<>"\'`]*[^\s<>"\'`.,;:)\]]'          # URL with any scheme
    r'|[\w.~-]*/[^\s:"\'`<>()\[\]]*[^\s:"\'`<>()\[\].,;]'                 # path containing a "/"
    r')'
)
# file extension at the end of a quoted name: 1-10 chars with at least one letter (.png, .c, .tar.gz)
EXTENSION = re.compile(r'\.[A-Za-z0-9]*[A-Za-z][A-Za-z0-9]*$')
# characters the label may paint over in front of a link
COVERABLE = frozenset(' \t"\'`([{<=:,@|')


def encode_hint(num: int, alphabet: str) -> str:
    # same algorithm as kitty's encode_hint() in kittens/hints/hints_generator.go
    res = ''
    while num >= 0:
        res = alphabet[num % len(alphabet)] + res
        num = num // len(alphabet) - 1
    return res


def final_index(idx: int, count: int, args, alphabet: str) -> int:
    # mirrors the renumbering at the end of kitty's find_marks() in kittens/hints/marks.go
    offset = max(0, args.hints_offset)
    if getattr(args, 'prefix_free', False):
        offset = max(offset, (max(count, 2) - 2) // (len(alphabet) - 1))
    if args.ascending:
        return idx + offset
    return (count - 1 - idx) + offset


def is_quoted_file(content: str) -> bool:
    if content != content.strip():
        return False
    ext = EXTENSION.search(content)
    return '/' in content or (ext is not None and len(ext.group()) <= 11)


def find_links(text: str) -> list[tuple[int, int]]:
    spans, pos = [], 0
    while (m := LINK.search(text, pos)) is not None:
        if m.group('quote') is None:
            spans.append(m.span())
            pos = m.end()
        elif is_quoted_file(m.group('quoted')):
            spans.append(m.span('quoted'))  # highlight/open the name without its quotes
            pos = m.end()
        else:
            pos = m.start() + 1  # not a file name: rescan from inside the quotes
    return spans


def mark(text, args, Mark, extra_cli_args, *a):
    # the alphabet is defined once, in the styled_hints action_alias (device.conf.template)
    alphabet = args.alphabet
    if not alphabet:
        raise SystemExit('kitty_hints.py: pass --alphabet (set it in the styled_hints action_alias)')
    spans = find_links(text)
    prev_end = 0
    for idx, (start, end) in enumerate(spans):
        need = len(encode_hint(final_index(idx, len(spans), args, alphabet), alphabet))
        span_start = start
        while start - span_start < need and span_start > prev_end and text[span_start - 1] in COVERABLE:
            span_start -= 1
        yield Mark(idx, span_start, end, text[start:end], {})
        prev_end = end
