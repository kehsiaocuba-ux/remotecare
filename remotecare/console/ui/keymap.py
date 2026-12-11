"""Translate Qt key events to RemoteCare protocol key names.

Protocol key names are pynput's Key attribute names ("enter", "ctrl", "f5"...)
or a single character.  Printable text without Ctrl/Alt/Meta is sent as an
`input.text` event so the remote keyboard layout does not matter.
"""
from __future__ import annotations

import sys

from PySide6.QtCore import Qt

SPECIAL = {
    Qt.Key_Return: "enter", Qt.Key_Enter: "enter", Qt.Key_Escape: "esc", Qt.Key_Tab: "tab",
    Qt.Key_Backtab: "tab", Qt.Key_Backspace: "backspace", Qt.Key_Delete: "delete", Qt.Key_Insert: "insert",
    Qt.Key_Home: "home", Qt.Key_End: "end", Qt.Key_PageUp: "page_up", Qt.Key_PageDown: "page_down",
    Qt.Key_Left: "left", Qt.Key_Right: "right", Qt.Key_Up: "up", Qt.Key_Down: "down",
    Qt.Key_Space: "space", Qt.Key_Shift: "shift", Qt.Key_Alt: "alt", Qt.Key_AltGr: "alt_gr",
    Qt.Key_CapsLock: "caps_lock", Qt.Key_NumLock: "num_lock", Qt.Key_ScrollLock: "scroll_lock",
    Qt.Key_Menu: "menu", Qt.Key_Print: "print_screen", Qt.Key_Pause: "pause",
}
# On macOS Qt reports Command as Key_Control and Control as Key_Meta.  Mapping
# Command -> "ctrl" is what a Mac admin wants on a Windows/Linux machine
# (Cmd+C = copy).  Use the "Send keys" menu for the real Windows/Cmd key.
SPECIAL[Qt.Key_Control] = "ctrl"
SPECIAL[Qt.Key_Meta] = "ctrl" if sys.platform == "darwin" else "cmd"
for i in range(1, 21):
    SPECIAL[getattr(Qt, f"Key_F{i}")] = f"f{i}"

MODIFIER_KEYS = {Qt.Key_Shift, Qt.Key_Control, Qt.Key_Alt, Qt.Key_Meta, Qt.Key_AltGr}


def translate(event):
    """Returns ("text", str) | ("key", name) | (None, None) for a QKeyEvent."""
    key = event.key()
    mods = event.modifiers()
    command_mods = mods & (Qt.ControlModifier | Qt.AltModifier | Qt.MetaModifier)
    if key in SPECIAL:
        return "key", SPECIAL[key]
    text = event.text()
    if text and text.isprintable() and not command_mods:
        return "text", text
    if Qt.Key_A <= key <= Qt.Key_Z:
        return "key", chr(key).lower()
    if Qt.Key_0 <= key <= Qt.Key_9:
        return "key", chr(key)
    if 0x20 < key < 0x7F:
        return "key", chr(key).lower()
    if text and text.isprintable():
        return "text", text
    return None, None


# Named combinations for the "Send keys" menu
COMBOS = [
    ("Ctrl+Alt+Del", ["ctrl", "alt", "delete"]),
    ("Alt+Tab", ["alt", "tab"]),
    ("Alt+F4", ["alt", "f4"]),
    ("Windows / Command key", ["cmd"]),
    ("Win+R (Run)", ["cmd", "r"]),
    ("Win+E (Explorer)", ["cmd", "e"]),
    ("Win+L (Lock)", ["cmd", "l"]),
    ("Ctrl+Shift+Esc (Task Manager)", ["ctrl", "shift", "esc"]),
    ("Ctrl+Esc (Start menu)", ["ctrl", "esc"]),
    ("Print Screen", ["print_screen"]),
    ("Cmd+Space (Spotlight)", ["cmd", "space"]),
    ("Cmd+Tab (macOS)", ["cmd", "tab"]),
    ("Ctrl+Alt+T (Linux terminal)", ["ctrl", "alt", "t"]),
]
