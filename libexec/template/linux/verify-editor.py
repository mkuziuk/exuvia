"""Run over SSH only during template verification, before any user artifact."""

import argparse
import runpy
import sys
import time

import gi

gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf

# Limit readback to the known editor and marker in this clean template. Never
# expose text values in the functional accessibility or recording commands.
app, window_id = sys.argv[1:]
if app.lower() not in {"gnome-text-editor", "l3afpad"}:
    sys.exit(1)
ui = runpy.run_path("/usr/local/bin/exuvia-linux-ui")
args = argparse.Namespace(app=app, window_title=None, window_id=window_id)
marker = "exuvia linux ui proof"


def expect_text(atspi, text, expected, message):
    for _ in range(10):
        if atspi.Text.get_text(text, 0, -1) == expected:
            return
        time.sleep(0.1)
    sys.exit(message)


for _ in range(10):
    atspi, _, application, window = ui["selected_tree"](args)
    for ref in ui["walk"](window):
        if ui["role_name"](ref.node) != "text" or not ui["is_visible"](ref.node, atspi):
            continue
        text = ref.node.get_text_iface()
        # Accessible.get_text() is a different (deprecated) method under GI.
        if text and atspi.Text.get_text(text, 0, -1) == marker:
            image = GdkPixbuf.Pixbuf.new_from_file("/tmp/exuvia-linux-proof.png")
            pixels = image.get_pixels()
            if len(set(pixels[::image.get_n_channels()])) < 2:
                sys.exit(1)
            # GTK4 may reject AT-SPI caret setters. Prove the insertion
            # point with real keystrokes on either side of the click.
            ui["activate_window"](atspi, application, window, True)
            ui["require_success"](
                ["xdotool", "key", "--clearmodifiers", "ctrl+Home", "x"], code="prefix_failed"
            )
            expect_text(atspi, text, "x" + marker, "Could not insert a prefix at the start of the marker")
            args.path = "/tmp/exuvia-linux-click.png"
            args.snapshot_id = ui["cmd_see"](args)["snapshot_id"]
            click_image = GdkPixbuf.Pixbuf.new_from_file(args.path)
            args.coords = f"{click_image.get_width() // 2},{click_image.get_height() // 2}"
            args.require_password = False
            ui["cmd_click"](args)
            args.clear = False
            args.text = "y"
            ui["cmd_type"](args)
            expect_text(atspi, text, "x" + marker + "y", "The click did not move the caret to the end")
            args.element_id = ref.element_id
            args.text = "/home/admin/Exuvia proof.pdf"
            ui["cmd_set_text"](args)
            args.text = marker
            ui["cmd_set_text"](args)
            print(f"{image.get_width()}x{image.get_height()}")
            sys.exit(0)
    time.sleep(0.1)
sys.exit(1)
