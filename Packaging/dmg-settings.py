"""Finder layout used by dmgbuild for the I Still Scan installer."""

from pathlib import Path

app = Path(defines["app"]).resolve()
files = [str(app)]
symlinks = {"Applications": "/Applications"}
filesystem = "APFS"
format = "UDZO"

background = defines["background"]
window_rect = ((180, 150), (620, 380))
default_view = "icon-view"
show_toolbar = False
show_sidebar = False
show_status_bar = False
show_pathbar = False
show_icon_preview = False
icon_size = 92
text_size = 13
icon_locations = {app.name: (163, 205), "Applications": (457, 205)}
