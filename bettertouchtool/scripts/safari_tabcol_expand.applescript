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
    return
   end try
  end repeat
  delay 0.05
 end repeat
end tell
