-- ffxi.lua — a native FFXI-window look: semi-transparent dark navy
-- panel (FFXI's own windows are navy, not black), a pale blue-white
-- frame, and a serif font like the game's UI text.
-- Matches the stats addon's ffxi skin.
return {
    name = 'ffxi',
    font = 'Times New Roman',
    hdr_size = 14,   -- accepted, unused: the panel has one font size
    val_size = 12,   -- the panel's font size
    pad = 6,
    cols = 4,        -- accepted, unused
    cell_w = 12,     -- accepted, unused
    layout = 'sections', -- accepted, unused
    bg = { r = 22, g = 32, b = 58, alpha = 200 },
    -- 2px pale blue-white frame, FFXI-window style.
    border_color = { 200, 215, 235 },
    border_size = 2,
    -- Subtle dark-navy gradient picture behind the text (same navy as
    -- the bg color, so it reads as the window even if the picture fails
    -- to load). image_alpha omitted = bg alpha (200).
    background_image = 'skins/backgrounds/ffxi.png',
    -- Rounded corners (~10px). Left-aligned: the Melodiel browser reads
    -- best left-aligned; set text_align = 'center' to center it.
    corner_radius = 10,
    text_align = 'left',
    palette = {
        white  = {255, 255, 255}, dim    = {150, 160, 180},
        blue   = {170, 200, 240}, amber  = {230, 200, 130},
        red    = {255, 140, 140}, green  = {160, 220, 160},
        cyan   = {170, 220, 235}, purple = {200, 180, 230},
        orange = {235, 190, 130}, rose   = {255, 190, 200},
        header = {255, 255, 255},
    },
}
