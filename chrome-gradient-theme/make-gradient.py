#!/usr/bin/env python3
"""Write the Chrome theme: images/frame.png (a gradient or an uploaded image) plus manifest colors.

Usage:
  python3 make-gradient.py --pick              open the picker page (gradient or image)
  python3 make-gradient.py TOP_HEX BOTTOM_HEX  e.g. 1e1b4b 7c3aed

Uses only the standard library, so no Pillow install is needed.
"""
import base64
import http.server
import json
import pathlib
import re
import struct
import sys
import webbrowser
import zlib

THEME_DIR = pathlib.Path(__file__).parent
FRAME_IMAGE_PATH = THEME_DIR / "images" / "frame.png"
MANIFEST_PATH = THEME_DIR / "manifest.json"
# Remembers the last two picked colors so the picker can start from them.
SAVED_COLORS_PATH = THEME_DIR / "gradient.json"
PICKER_PAGE_PATH = THEME_DIR / "picker.html"
# Chrome caches the built theme here. Deleting it makes the next load use the new colors.
CHROME_THEME_CACHE_PATH = THEME_DIR / "Cached Theme.pak"

# Chrome tiles the frame image. A tall image keeps the gradient from
# repeating on big screens. Width does not matter for a vertical gradient.
IMAGE_WIDTH = 16
IMAGE_HEIGHT = 2400

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
HEX_COLOR_PATTERN = re.compile(r"^#?[0-9a-fA-F]{6}$")


def parse_hex_color(hex_color):
    if not HEX_COLOR_PATTERN.match(hex_color):
        raise ValueError(f"not a 6-digit hex color: {hex_color!r}")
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
        PNG_SIGNATURE
        + png_chunk(b"IHDR", header)
        + png_chunk(b"IDAT", zlib.compress(b"".join(rows), 9))
        + png_chunk(b"IEND", b"")
    )


def perceived_brightness(rgb):
    red, green, blue = rgb
    return 0.299 * red + 0.587 * green + 0.114 * blue


def pick_text_colors(background_rgb):
    """Return (active, inactive) tab text colors that read well on the background."""
    if perceived_brightness(background_rgb) > 150:
        return [24, 24, 27], [82, 82, 91]
    return [244, 244, 245], [196, 196, 204]


def write_frame(png_bytes, background_rgb):
    """Write the frame image, and set the frame and tab text colors to match it."""
    CHROME_THEME_CACHE_PATH.unlink(missing_ok=True)
    FRAME_IMAGE_PATH.parent.mkdir(exist_ok=True)
    FRAME_IMAGE_PATH.write_bytes(png_bytes)

    frame_rgb = [round(channel) for channel in background_rgb]
    active_text_rgb, inactive_text_rgb = pick_text_colors(background_rgb)
    manifest = json.loads(MANIFEST_PATH.read_text())
    manifest["theme"]["colors"].update({
        "frame": frame_rgb,
        "frame_inactive": frame_rgb,
        "tab_background_text": active_text_rgb,
        "tab_background_text_inactive": inactive_text_rgb,
    })
    MANIFEST_PATH.write_text(json.dumps(manifest, indent=2) + "\n")


def write_theme(top_hex, bottom_hex):
    top_rgb = parse_hex_color(top_hex)
    bottom_rgb = parse_hex_color(bottom_hex)
    average_rgb = [(top + bottom) / 2 for top, bottom in zip(top_rgb, bottom_rgb)]
    write_frame(build_gradient_png(top_rgb, bottom_rgb), average_rgb)

    saved_colors = {"top": "#" + top_hex.lstrip("#"), "bottom": "#" + bottom_hex.lstrip("#")}
    SAVED_COLORS_PATH.write_text(json.dumps(saved_colors, indent=2) + "\n")
    print(f"wrote theme ({saved_colors['top']} -> {saved_colors['bottom']})")


def write_image_theme(png_base64, average_rgb):
    """Save a PNG the picker page already sized to the screen."""
    png_bytes = base64.b64decode(png_base64, validate=True)
    if not png_bytes.startswith(PNG_SIGNATURE):
        raise ValueError("image is not a PNG")
    if len(average_rgb) != 3 or not all(0 <= channel <= 255 for channel in average_rgb):
        raise ValueError(f"bad average color: {average_rgb!r}")
    write_frame(png_bytes, average_rgb)
    print(f"wrote image theme ({len(png_bytes) // 1024} KB)")


class PickerRequestHandler(http.server.BaseHTTPRequestHandler):
    def send_body(self, status_code, content_type, body):
        self.send_response(status_code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/":
            self.send_body(200, "text/html; charset=utf-8", PICKER_PAGE_PATH.read_bytes())
        elif self.path == "/colors":
            self.send_body(200, "application/json", SAVED_COLORS_PATH.read_bytes())
        else:
            self.send_body(404, "text/plain", b"not found")

    def do_POST(self):
        # Only the picker page itself may save, not some other site in the browser.
        own_origin = f"http://127.0.0.1:{self.server.server_port}"
        if self.path not in ("/save", "/save-image") or self.headers.get("Origin") != own_origin:
            self.send_body(403, "text/plain", b"forbidden")
            return
        request_length = int(self.headers.get("Content-Length", 0))
        try:
            request_body = json.loads(self.rfile.read(request_length))
            if self.path == "/save":
                write_theme(request_body["top"], request_body["bottom"])
            else:
                write_image_theme(request_body["pngBase64"], request_body["averageRgb"])
        except (ValueError, KeyError, TypeError) as error:
            self.send_body(400, "text/plain", str(error).encode())
            return
        self.send_body(200, "application/json", b'{"saved": true}')

    def log_message(self, *args):
        pass


def run_picker():
    server = http.server.HTTPServer(("127.0.0.1", 0), PickerRequestHandler)
    picker_url = f"http://127.0.0.1:{server.server_port}/"
    print(f"color picker at {picker_url}  (Ctrl+C to stop)")
    webbrowser.open(picker_url)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print()


def main():
    if sys.argv[1:] == ["--pick"]:
        run_picker()
    elif len(sys.argv) == 3:
        write_theme(sys.argv[1], sys.argv[2])
    else:
        print(__doc__)
        sys.exit(1)


if __name__ == "__main__":
    main()
