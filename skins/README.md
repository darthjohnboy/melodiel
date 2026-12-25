# Melodiel browser skins

The browser panel (`//mel ui`) can be skinned. Skins live in `skins/`,
one file per skin, each returning a table. Switch with
`//mel skin <name>`, list with `//mel skins`. The file is re-read from
disk every time you switch, so edit a skin, run `//mel skin <name>`,
and see it instantly — no `//lua reload melodiel` needed. A malformed
skin file falls back to the previous skin with a chat warning, never a
crash. Files starting with `_` are ignored (that's where the template
lives). Any field a skin omits falls back to the `default` skin's value.

Field names match the stats addon wherever they apply, so a skin's look
is portable between the two addons.

## Shipped skins

| Skin | Look |
|---|---|
| `default` | The v1.6.0 look: Consolas 12, black bg alpha 200, yellow title, green selection, gray hints. Left-aligned, square corners, no border, no picture. |
| `xiv` | FFXIV-window look: dark blue-grey bg (25,35,55), muted gold 2px border, background picture, rounded corners. |
| `ffxi` | Native FFXI-window look: dark navy bg (22,32,58), Times New Roman, pale blue-white 2px border, background picture, rounded corners. |
| `ff1` | Classic Final Fantasy I menu: deep blue bg (0,0,168), white 2px border, Courier New 8-bit-style text, background picture, rounded corners. For the authentic 8-bit font, install the free "Press Start 2P" font (Google Fonts) and set `font = 'Press Start 2P'` in the skin. |

All four shipped skins are **left-aligned** — the browser reads best
left-aligned. `text_align = 'center'` (or `'right'`) is available as an
option in any skin file if you want the title, tab row, and list rows
centered instead.

Click targets follow the skin: the clickable areas (tabs, rows,
play/stop) are computed from the same layout the render uses, so they
move with the panel when you drag it and resize with the skin's font
size, padding, and alignment. Changing a skin's font size or padding
moves the click targets with it — nothing is hardcoded.

## How to make your own skin

1. Copy `skins/_template.lua.example` to `skins/<yourname>.lua`.
2. Edit the values (every field is documented in the template).
3. Run `//mel skin <yourname>` — the file is re-read, so edits show up
   immediately. `//mel skins` lists it without a reload.

To use your own background picture: drop any PNG into
`skins/backgrounds/` and set
`background_image = "skins/backgrounds/<your file>.png"` in the skin.
Dark, low-contrast pictures work best so the white text stays readable.
For rounded corners the picture should itself be a rounded PNG with
transparent corners (like the shipped ones); a square picture under a
rounded border will poke out at the corners.

## Field reference

Every field is optional; omitting it falls back to `default`.

| Field | What it does | Default |
|---|---|---|
| `name` | Display name in `//mel skins` | file name |
| `font` | Panel font (any font Windower knows) | `'Consolas'` |
| `val_size` | Panel font size (the panel has one size) | `12` |
| `hdr_size` | Accepted, unused (single-font panel) | `12` |
| `pad` | Padding in pixels between the bg edge and the text | `6` |
| `cols`, `cell_w`, `layout` | Accepted, unused (no grid in the browser) | `4`, `12`, `'grid'` |
| `bg` | Background `{r, g, b, alpha}` | black, alpha `200` |
| `border_color`, `border_size` | Frame color / thickness in px (`0` = none) | none / `0` |
| `background_image` | Picture path relative to the addon folder | none |
| `image_alpha` | Picture opacity, 0-255 or 0-1 fraction | `bg.alpha` |
| `title_color` | Title line color (title text itself is generated) | `palette.header` |
| `title`, `title_font`, `title_size` | Accepted, unused (title is generated) | — |
| `show_title` | Show the title line at all | `true` |
| `section_header_*`, `show_section_headers` | Accepted, unused (no sections) | — |
| `label_color`, `value_color`, `value_font` | Accepted, unused (one font; palette drives colors) | — |
| `line_spacing`, `section_spacing` | Accepted, unused (one texts object) | `0` |
| `hidden_sections`, `section_order` | Accepted, unused (no sections) | — |
| `stroke_color`, `stroke_width` | Accepted, unused (texts has no stroke setting) | — |
| `corner_radius` | `0` = square; any positive value = rounded corners (~10px, fixed by the shipped assets) | `0` |
| `text_align` | `'left'`, `'center'`, or `'right'` | `'left'` |
| `palette` | 11 colors (see below) | v1.6.0 colors |

Palette colors and where the browser uses them:

| Color | Used for |
|---|---|
| `white` | Default text color |
| `dim` | Muted hints (the gray help lines) |
| `green` | Selection highlight (the `>` row) |
| `header` | Title line color |
| `blue`, `amber`, `red`, `cyan`, `purple`, `orange`, `rose` | Accepted, unused in the browser (kept so a skin copied from stats still loads) |
