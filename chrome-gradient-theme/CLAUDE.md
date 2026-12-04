# Chrome gradient theme

A static Chrome theme: a gradient image behind the window frame, which is
where the native vertical tab strip draws.

- Pick colors: `python3 make-gradient.py --pick` opens a local page with a live
  preview. Save writes `images/frame.png`, the manifest colors (frame and tab
  text) and `gradient.json`. Or skip the page: `python3 make-gradient.py <top hex> <bottom hex>`.
- Load: `chrome://extensions` → Developer mode → Load unpacked → this folder.
- Chrome hides themes from the `chrome://extensions` list, so there's no
  reload button. To apply new colors, Load unpacked this folder again. The
  active theme shows under Settings → Appearance → Theme.
- Chrome has no runtime theme API, so the picker can't apply colors live.
- Saving deletes `Cached Theme.pak`, which Chrome writes here, so a stale
  cache can't hide the new colors.
