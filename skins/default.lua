-- default.lua — the Melodiel browser as it has always looked (v1.6.0).
-- This is the built-in fallback: any field another skin omits falls
-- back to the values here, so a skin can override a single color.
return {
    name = 'default',
    font = 'Consolas',
    hdr_size = 12,   -- accepted, unused: the panel has one font size
    val_size = 12,   -- the panel's font size
    pad = 6,
    cols = 4,        -- accepted, unused (no grid in the browser)
    cell_w = 12,     -- accepted, unused
    layout = 'grid', -- accepted, unused (the browser is one layout)
    bg = { r = 0, g = 0, b = 0, alpha = 200 },
    -- Left-aligned, square corners, no border, no picture — the v1.6.0 look.
    text_align = 'left',
    palette = {
        white  = {255, 255, 255}, dim    = {160, 160, 160},
        blue   = {120, 180, 255}, amber  = {255, 210, 120},
        red    = {255, 100, 100}, green  = {120, 255, 120},
        cyan   = {100, 200, 255}, purple = {205, 160, 255},
        orange = {255, 180, 120}, rose   = {255, 160, 190},
        header = {255, 220, 0},
    },
}
