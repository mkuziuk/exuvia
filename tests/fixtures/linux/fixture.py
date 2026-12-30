import os

import gi

os.environ['GTK_USE_PORTAL'] = '1'
gi.require_version('Gtk', '3.0')
from gi.repository import GLib, Gtk


def choose_path(_):
    # Exercise the desktop's chooser in its own process. Even a mistaken
    # confirmation cannot create a file. The fixture never uses the path.
    chooser = Gtk.FileChooserNative.new(
        'Exuvia path proof', window, Gtk.FileChooserAction.SAVE, 'Select', 'Cancel')
    chooser.set_current_name('initial.txt')
    response = chooser.run()
    chooser.destroy()
    status.set_text('exuvia fixture canceled' if response == Gtk.ResponseType.CANCEL
                    else 'exuvia fixture unexpected response')


GLib.set_prgname('exuvia-fixture')
window = Gtk.Window(title='Exuvia Fixture')
window.set_default_size(640, 360)
window.connect('destroy', Gtk.main_quit)
box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=20)
box.set_border_width(24)
window.add(box)
status = Gtk.Label(label='exuvia fixture ready')
box.pack_start(status, True, True, 0)
entry = Gtk.Entry()
entry.get_accessible().set_name('Fixture input')
box.pack_start(entry, False, False, 0)
button = Gtk.Button(label='Change state')
button.connect('clicked', lambda _: status.set_text('exuvia fixture changed: ' + entry.get_text()))
box.pack_start(button, False, False, 0)
choose = Gtk.Button(label='Choose path')
choose.connect('clicked', choose_path)
box.pack_start(choose, False, False, 0)
window.show_all()
Gtk.main()
