"""make-icons.py: icon.ico and icon-idle.ico (gray, faded) for MacPopupHooks.exe, from MacPopup's Resources/AppIcon.png.

python3 -I make-icons.py (needs Pillow)
"""
import os
import sys

from PIL import Image, ImageOps

here = os.path.dirname(os.path.abspath(sys.argv[0]))
icon = Image.open(os.path.join(here, '../../Resources/AppIcon.png')).convert('RGBA')
sizes = [(16, 16), (20, 20), (24, 24), (32, 32), (40, 40), (48, 48), (64, 64), (256, 256)]
icon.save(os.path.join(here, 'icon.ico'), sizes=sizes)
gray = ImageOps.grayscale(icon).convert('RGBA')
gray.putalpha(icon.getchannel('A').point(lambda a: a * 55 // 100))
gray.save(os.path.join(here, 'icon-idle.ico'), sizes=sizes)
