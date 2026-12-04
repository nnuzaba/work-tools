# Chrome gradient theme

A static Chrome theme: a gradient image behind the window frame, which is
where the native vertical tab strip draws.

- Change colors: `python3 make-gradient.py <top hex> <bottom hex>`, then update
  `frame` and the text colors in `manifest.json` to match.
- Load: `chrome://extensions` → Developer mode → Load unpacked → this folder.
- Reload after changes: hit the reload icon on its card in `chrome://extensions`.
- Chrome has no runtime theme API, so there's no live color picker. Every
  change means regenerate and reload.
