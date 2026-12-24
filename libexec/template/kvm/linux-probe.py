#!/usr/bin/python3
import gi
gi.require_version('Gtk', '3.0')
from gi.repository import Gtk

window = Gtk.Window(title='Maclab Template Probe')
window.set_default_size(640, 360)
window.connect('destroy', Gtk.main_quit)
box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=20)
box.set_border_width(24)
window.add(box)
box.pack_start(Gtk.Label(label='maclab template ready'), True, True, 0)
entry = Gtk.Entry()
entry.get_accessible().set_name('Template input')
box.pack_start(entry, False, False, 0)
window.show_all()
Gtk.main()
