-- ff1.lua — a classic Final Fantasy I (NES) menu look: the famous deep
-- blue window, white frame, white 8-bit-style text.
-- Matches the stats addon's ff1 skin.
return {
    name = 'ff1',
    -- 8-bit-style text. 'Courier New' is the closest pixel-ish font on
    -- stock Windows. For the authentic 8-bit look, install the free
    -- "Press Start 2P" font (Google Fonts) and set font = 'Press Start 2P'
    -- here — any installed font works.
    font = 'Courier New',
    hdr_size = 12,   -- accepted, unused: the panel has one font size
    val_size = 12,   -- the panel's font size
    pad = 6,
    cols = 4,        -- accepted, unused
    cell_w = 12,     -- accepted, unused
    layout = 'sections', -- accepted, unused
    -- The classic FF1 menu blue.
    bg = { r = 0, g = 0, b = 168, alpha = 200 },
    -- 2px white frame, FF1-window style.
    border_color = { 255, 255, 255 },
    border_size = 2,
    -- Subtle deep-blue gradient picture behind the text (same blue as
    -- the bg color, so it reads as the window even if the picture fails
    -- to load). image_alpha omitted = bg alpha (200).
    background_image = 'skins/backgrounds/ff1.png',
    -- Rounded corners (~10px). Left-aligned: the Melodiel browser reads
    -- best left-aligned; set text_align = 'center' to center it.
    corner_radius = 10,
    text_align = 'left',
    palette = {
        white  = {255, 255, 255}, dim    = {180, 180, 255},
        blue   = {150, 200, 255}, amber  = {255, 220, 130},
        red    = {255, 120, 120}, green  = {150, 255, 150},
        cyan   = {150, 220, 255}, purple = {210, 180, 255},
        orange = {255, 190, 140}, rose   = {255, 180, 210},
        header = {255, 255, 255},
    },
}
