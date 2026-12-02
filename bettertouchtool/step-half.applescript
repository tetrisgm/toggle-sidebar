use framework "AppKit"
use scripting additions

on run
    set direction to SWIPE_DIRECTION
    tell application "System Events"
        set owner to first application process whose frontmost is true
        if not (exists attribute "AXFocusedWindow" of owner) then return
        set win to value of attribute "AXFocusedWindow" of owner
        if win is missing value then return
        if exists attribute "AXFullScreen" of win then
            if value of attribute "AXFullScreen" of win then return
        end if
        set {wx, wy} to position of win
        set {ww, wh} to size of win
    end tell
    set displays to current application's NSScreen's screens()
    set primaryHeight to item 2 of item 2 of ((displays's firstObject()'s frame()) as list)
    set frames to {}
    repeat with displayRef in displays
        set {{sx, sy}, {sw, sh}} to (displayRef's visibleFrame()) as list
        set end of frames to {sx, primaryHeight - sy - sh, sw, sh}
    end repeat
    set target to my destination({wx, wy, ww, wh}, frames, direction)
    if target is missing value then return
    tell application "System Events"
        set size of win to items 3 thru 4 of target
        set position of win to items 1 thru 2 of target
        set size of win to items 3 thru 4 of target
    end tell
end run

on destination(windowFrame, frames, direction)
    set {wx, wy, ww, wh} to windowFrame
    set bestArea to 0
    repeat with f in frames
        set {x, y, w, h} to contents of f
        set area to my overlap(wx, ww, x, w) * my overlap(wy, wh, y, h)
        if area > bestArea then
            set bestArea to area
            set source to contents of f
        end if
    end repeat
    if bestArea = 0 then return missing value
    set {x, y, w, h} to source
    set side to direction
    set edgeGap to wx - x
    if direction = 1 then set edgeGap to x + w - wx - ww
    if (my magnitude(edgeGap) ≤ 16) and (my magnitude(ww - w / 2) ≤ 16) then
        set nearest to missing value
        set bestOverlap to 0
        repeat with f in frames
            set {nx, ny, nw, nh} to contents of f
            set gap to nx - (x + w)
            if direction = -1 then set gap to x - (nx + nw)
            set sharedHeight to my overlap(y, h, ny, nh)
            if gap ≥ 0 and sharedHeight > 0 then
                if nearest is missing value or gap < nearest or (gap = nearest and sharedHeight > bestOverlap) then
                    set nearest to gap
                    set bestOverlap to sharedHeight
                    set neighbor to contents of f
                end if
            end if
        end repeat
        if nearest is missing value then return missing value
        set {x, y, w, h} to neighbor
        set side to -direction
    end if
    set halfWidth to w div 2
    if side = -1 then return {x, y, halfWidth, h}
    return {x + halfWidth, y, w - halfWidth, h}
end destination

on overlap(a, lengthA, b, lengthB)
    set lo to a
    if b > lo then set lo to b
    set hi to a + lengthA
    if b + lengthB < hi then set hi to b + lengthB
    if hi ≤ lo then return 0
    return hi - lo
end overlap

on magnitude(n)
    if n < 0 then return -n
    return n
end magnitude
