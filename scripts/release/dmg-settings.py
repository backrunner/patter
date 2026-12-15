import os

defines = globals().get('defines', {})
application = os.path.abspath(defines.get('app', 'dist/Patter.app'))
background = os.path.abspath(defines.get('background', 'dist/.dmg-background/background.png'))
icon = os.path.abspath(defines.get('icon', os.path.join(application, 'Contents/Resources/Patter.icns')))

format = 'ULFO'
size = None
files = [(application, 'Patter.app')]
symlinks = {'Applications': '/Applications'}
window_rect = ((180, 160), (660, 400))
icon_locations = {'Patter.app': (185, 174), 'Applications': (475, 174)}
icon_size = 96
text_size = 12
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
include_icon_view_settings = True
include_list_view_settings = False
default_view = 'icon-view'
arrange_by = None
