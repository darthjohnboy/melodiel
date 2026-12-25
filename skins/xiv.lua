-- xiv.lua — an FFXIV-style look: dark blue-grey panel, light text,
-- blue header accent, slightly larger type (still readable at 4K).
-- Matches the stats addon's xiv skin.
return {
    name = 'xiv',
    font = 'Consolas',
    hdr_size = 15,   -- accepted, unused: the panel has one font size
    val_size = 13,   -- the panel's font size
    pad = 6,
    cols = 4,        -- accepted, unused
    cell_w = 12,     -- accepted, unused
    layout = 'sections', -- accepted, unused
    bg = { r = 25, g = 35, b = 55, alpha = 200 },
    -- 2px muted gold/brass frame, FFXIV-window style.
    border_color = { 150, 130, 90 },
    border_size = 2,
    -- Subtle dark blue-grey gradient picture behind the text (same
    -- blue-grey as the bg color, so it reads as the window even if the
    -- picture fails to load). image_alpha omitted = bg alpha (200).
    background_image = 'skins/backgrounds/xiv.png',
    -- Rounded corners (~10px). Left-aligned: the Melodiel browser reads
    -- best left-aligned; set text_align = 'center' to center it.
    corner_radius = 10,
    text_align = 'left',
    palette = {
        white  = {235, 235, 235}, dim    = {140, 140, 150},
        blue   = {130, 190, 255}, amber  = {255, 210, 120},
        red    = {255, 110, 110}, green  = {130, 255, 130},
        cyan   = {130, 255, 255}, purple = {210, 170, 255},
        orange = {255, 185, 125}, rose   = {255, 170, 195},
        header = {140, 190, 255},
    },
}
