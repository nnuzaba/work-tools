# Chrome gradient theme

A static Chrome theme: a gradient image behind the window frame, which is
where the native vertical tab strip draws.

- Pick a background: `python3 make-gradient.py --pick` (alias `tabcolors`) opens a
  local page with a live preview. Pick a gradient, or upload an image. The page
  scales an image to cover the screen, because Chrome draws the frame image at
  real size from the window's top-left, with no scaling. Save writes
  `images/frame.png` and the manifest colors (frame and tab text). Or skip the
  page: `python3 make-gradient.py <top hex> <bottom hex>`.
- `images/frame.png` is gitignored because uploaded photos shouldn't land in
  this public repo. After cloning, run `make-gradient.py` once before loading.
- Load: `chrome://extensions` → Developer mode → Load unpacked → this folder.
- Chrome hides themes from the `chrome://extensions` list, so there's no
  reload button. To apply new colors, Load unpacked this folder again. The
  active theme shows under Settings → Appearance → Theme.
- Chrome has no runtime theme API, so the picker can't apply colors live.
- Saving deletes `Cached Theme.pak`, which Chrome writes here, so a stale
  cache can't hide the new colors.
