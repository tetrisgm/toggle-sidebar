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
