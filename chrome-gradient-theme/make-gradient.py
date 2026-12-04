#!/usr/bin/env python3
"""Write images/frame.png, a top-to-bottom gradient for the Chrome theme.

Usage: python3 make-gradient.py [TOP_HEX] [BOTTOM_HEX]
Example: python3 make-gradient.py 1e1b4b 7c3aed

Uses only the standard library, so no Pillow install is needed.
"""
import pathlib
import struct
import sys
import zlib

# Chrome tiles the frame image. A tall image keeps the gradient from
# repeating on big screens. Width does not matter for a vertical gradient.
IMAGE_WIDTH = 16
IMAGE_HEIGHT = 2400


def parse_hex_color(hex_color):
    hex_color = hex_color.lstrip("#")
    return tuple(int(hex_color[i:i + 2], 16) for i in (0, 2, 4))


def png_chunk(chunk_type, data):
    body = chunk_type + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))


def build_gradient_png(top_rgb, bottom_rgb):
    rows = []
    for y in range(IMAGE_HEIGHT):
        progress = y / (IMAGE_HEIGHT - 1)
        pixel = bytes(
            round(top + (bottom - top) * progress)
            for top, bottom in zip(top_rgb, bottom_rgb)
        )
        # Each PNG row starts with a filter byte; 0 means "no filter".
        rows.append(b"\x00" + pixel * IMAGE_WIDTH)
    header = struct.pack(">IIBBBBB", IMAGE_WIDTH, IMAGE_HEIGHT, 8, 2, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", header)
        + png_chunk(b"IDAT", zlib.compress(b"".join(rows), 9))
        + png_chunk(b"IEND", b"")
    )


def main():
    top_hex = sys.argv[1] if len(sys.argv) > 1 else "1e1b4b"
    bottom_hex = sys.argv[2] if len(sys.argv) > 2 else "7c3aed"
    output_path = pathlib.Path(__file__).parent / "images" / "frame.png"
    output_path.parent.mkdir(exist_ok=True)
    output_path.write_bytes(
        build_gradient_png(parse_hex_color(top_hex), parse_hex_color(bottom_hex))
    )
    print(f"wrote {output_path} ({top_hex} -> {bottom_hex})")


if __name__ == "__main__":
    main()
