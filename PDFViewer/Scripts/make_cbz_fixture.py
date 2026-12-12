#!/usr/bin/env python3
"""Generate a deterministic CBZ fixture (sample.cbz) for UI tests without external dependencies."""

from __future__ import annotations

import argparse
from pathlib import Path
import struct
import zipfile
import zlib

WIDTH = 600
HEIGHT = 900

# 5x7 block-pixel bitmaps for digits 1..6 (no font dependencies).
DIGIT_GLYPHS: dict[int, tuple[str, ...]] = {
    1: (
        "..#..",
        ".##..",
        "..#..",
        "..#..",
        "..#..",
        "..#..",
        ".###.",
    ),
    2: (
        ".###.",
        "#...#",
        "....#",
        "..##.",
        ".#...",
        "#....",
        "#####",
    ),
    3: (
        "####.",
        "....#",
        "....#",
        ".###.",
        "....#",
        "....#",
        "####.",
    ),
    4: (
        "#...#",
        "#...#",
        "#...#",
        "#####",
        "....#",
        "....#",
        "....#",
    ),
    5: (
        "#####",
        "#....",
        "#....",
        "####.",
        "....#",
        "....#",
        "####.",
    ),
    6: (
        ".###.",
        "#....",
        "#....",
        "####.",
        "#...#",
        "#...#",
        ".###.",
    ),
}

# (background_rgb, foreground_rgb) pairs for pages 1..6.
PAGE_PALETTES: dict[int, tuple[tuple[int, int, int], tuple[int, int, int]]] = {
    1: ((232, 82, 74), (255, 250, 240)),
    2: ((46, 134, 193), (255, 255, 255)),
    3: ((46, 160, 102), (255, 255, 255)),
    4: ((230, 145, 38), (34, 28, 22)),
    5: ((138, 86, 196), (255, 255, 255)),
    6: ((42, 62, 80), (242, 212, 92)),
}


def png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)


def encode_rgb_png(width: int, height: int, pixels: bytearray) -> bytes:
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    compressed = zlib.compress(bytes(pixels), level=6)
    return (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"IDAT", compressed)
        + png_chunk(b"IEND", b"")
    )


def fill_rect(
    buffer: bytearray,
    width: int,
    height: int,
    x0: int,
    y0: int,
    rect_w: int,
    rect_h: int,
    color: tuple[int, int, int],
) -> None:
    stride = 1 + width * 3
    r, g, b = color
    x_start = max(0, x0)
    x_end = min(width, x0 + rect_w)
    y_start = max(0, y0)
    y_end = min(height, y0 + rect_h)
    if x_start >= x_end or y_start >= y_end:
        return

    row_segment = bytes((r, g, b)) * (x_end - x_start)
    for y in range(y_start, y_end):
        offset = y * stride + 1 + x_start * 3
        buffer[offset : offset + len(row_segment)] = row_segment


def render_page_png(page_number: int) -> bytes:
    bg, fg = PAGE_PALETTES[page_number]
    stride = 1 + WIDTH * 3
    buffer = bytearray(stride * HEIGHT)

    bg_row = b"\x00" + bytes(bg) * WIDTH
    for y in range(HEIGHT):
        start = y * stride
        buffer[start : start + stride] = bg_row

    # Border frame
    inset = 24
    thickness = 12
    fill_rect(buffer, WIDTH, HEIGHT, inset, inset, WIDTH - inset * 2, thickness, fg)
    fill_rect(buffer, WIDTH, HEIGHT, inset, HEIGHT - inset - thickness, WIDTH - inset * 2, thickness, fg)
    fill_rect(buffer, WIDTH, HEIGHT, inset, inset, thickness, HEIGHT - inset * 2, fg)
    fill_rect(buffer, WIDTH, HEIGHT, WIDTH - inset - thickness, inset, thickness, HEIGHT - inset * 2, fg)

    # Large centered 5x7 block-pixel page number
    glyph = DIGIT_GLYPHS[page_number]
    cell_size = 56
    glyph_w = 5 * cell_size
    glyph_h = 7 * cell_size
    origin_x = (WIDTH - glyph_w) // 2
    origin_y = (HEIGHT - glyph_h) // 2

    for row_idx, row_pattern in enumerate(glyph):
        for col_idx, ch in enumerate(row_pattern):
            if ch == "#":
                fill_rect(
                    buffer,
                    WIDTH,
                    HEIGHT,
                    origin_x + col_idx * cell_size,
                    origin_y + row_idx * cell_size,
                    cell_size,
                    cell_size,
                    fg,
                )

    return encode_rgb_png(WIDTH, HEIGHT, buffer)


def write_sample_cbz(output_path: Path) -> None:
    output_path.parent.mkdir(parents=True, exist_ok=True)
    fixed_time = (2026, 1, 1, 0, 0, 0)

    def write_entry(zf: zipfile.ZipFile, arcname: str, data: bytes) -> None:
        info = zipfile.ZipInfo(filename=arcname, date_time=fixed_time)
        info.compress_type = zipfile.ZIP_DEFLATED
        zf.writestr(info, data)

    comic_info_xml = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        "<ComicInfo>\n"
        "  <Title>Sample CBZ Fixture</Title>\n"
        "  <PageCount>6</PageCount>\n"
        "</ComicInfo>\n"
    ).encode("utf-8")

    apple_double_stub = b"\x00\x05\x16\x07\x00\x02\x00\x00Mac OS X        "

    with zipfile.ZipFile(output_path, mode="w", compression=zipfile.ZIP_DEFLATED) as zf:
        for page_number in range(1, 7):
            write_entry(zf, f"vol/p{page_number}.png", render_page_png(page_number))
        write_entry(zf, "__MACOSX/._p1.png", apple_double_stub)
        write_entry(zf, "ComicInfo.xml", comic_info_xml)


def main() -> None:
    default_output = (
        Path(__file__).resolve().parent.parent
        / "PDFViewerUITests"
        / "Fixtures"
        / "sample.cbz"
    )
    parser = argparse.ArgumentParser(description="Generate sample.cbz fixture for UI tests.")
    parser.add_argument(
        "--output",
        type=Path,
        default=default_output,
        help=f"Output CBZ file path (default: {default_output})",
    )
    args = parser.parse_args()
    write_sample_cbz(args.output)


if __name__ == "__main__":
    main()
