-- Toggle between Separate and expanded Vertical using the same sequences as hover.
set verticalNow to false
tell application "System Events" to tell process "Safari"
 repeat with win in windows
  try
   get value of splitter 2 of splitter group 1 of win
   set verticalNow to true
   exit repeat
  end try
 end repeat
end tell
if verticalNow then
-- Remember the expanded width, then switch directly to Separate.
-- Do not hide/collapse the sidebar first: that sequence left a grey column in Safari 27.3.
set f to (POSIX path of (path to home folder)) & ".config/safari-tabcol-width"
tell application "System Events" to tell process "Safari"
 repeat with win in windows
  try
   set v to (value of splitter 2 of splitter group 1 of win) as real
   if v > 80 then do shell script "printf %s " & (round v) & " > " & quoted form of f
   exit repeat
  end try
 end repeat
 click menu item "Separate" of menu 1 of menu item "Tab Layout" of menu "View" of menu bar item "View" of menu bar 1
end tell

else
-- Switch directly to Vertical, then restore the expanded column width.
set f to (POSIX path of (path to home folder)) & ".config/safari-tabcol-width"
set w to 240
try
 set w to (do shell script "cat " & quoted form of f) as integer
end try
if w < 120 then set w to 240
tell application "System Events" to tell process "Safari"
 click menu item "Vertical" of menu 1 of menu item "Tab Layout" of menu "View" of menu bar item "View" of menu bar 1
 repeat 10 times
  repeat with win in windows
   try
    set value of splitter 2 of splitter group 1 of win to w
    my writeTabGeometry()
    return
   end try
  end repeat
  delay 0.05
 end repeat
end tell

end if

on writeTabGeometry()
-- Writes the position of every tab row in Safari's vertical tab column (front browser window) for edge-sidebar's
-- tab scrubbing, to ~/.config/safari-tab-geometry. One line per tab, in Safari's tab order: "x y width height"
-- in screen points (origin top left).
set f to (POSIX path of (path to home folder)) & ".config/safari-tab-geometry"
set o to ""
tell application "System Events" to tell process "Safari"
 repeat with win in windows
  try
   set g to UI element 2 of splitter group 1 of win
   set ps to position of every UI element of g
   set ss to size of every UI element of g
   repeat with i from 1 to count of ps
    set p to item i of ps
    set s to item i of ss
    set o to o & ((item 1 of p) as integer) & " " & ((item 2 of p) as integer) & " " & ((item 1 of s) as integer) & " " & ((item 2 of s) as integer) & linefeed
   end repeat
   exit repeat
  end try
 end repeat
end tell
do shell script "printf %s " & quoted form of o & " > " & quoted form of f

end writeTabGeometry
