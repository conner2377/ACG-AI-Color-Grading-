"""앱 아이콘(app_icon.ico) 생성: 앱 로고(보라색 조리개)를 그려서 여러 크기로 저장.
사용: python scripts/make_icon.py
"""
import math
import os
from PIL import Image, ImageDraw

S = 1024  # draw large, then downscale for smooth edges
root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
out = os.path.join(root, 'app', 'windows', 'runner', 'resources', 'app_icon.ico')

img = Image.new('RGBA', (S, S), (0, 0, 0, 0))
# Dark rounded tile.
d = ImageDraw.Draw(img)
d.rounded_rectangle([0, 0, S - 1, S - 1], radius=int(S * 0.22), fill=(16, 16, 18, 255))

# Lavender gradient disc (top-left #ADA2E6 -> bottom-right #968AD4), as in accentGradient.
c = S / 2
r = S * 0.40
grad = Image.new('RGBA', (S, S))
a, b = (0xAD, 0xA2, 0xE6), (0x96, 0x8A, 0xD4)
gp = grad.load()
for y in range(S):
    for x in range(S):
        t = (x + y) / (2 * S)
        gp[x, y] = tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3)) + (255,)
mask = Image.new('L', (S, S), 0)
ImageDraw.Draw(mask).ellipse([c - r, c - r, c + r, c + r], fill=255)
img.paste(grad, (0, 0), mask)

# Six aperture blades, same geometry as _AperturePainter.
d = ImageDraw.Draw(img)
w = max(2, int(r * 0.11))
inner = r * 0.62
dark = (11, 11, 12, 255)
for i in range(6):
    ang = i * math.pi / 3 - math.pi / 2
    p0 = (c + math.cos(ang) * inner * 0.55, c + math.sin(ang) * inner * 0.55)
    p1 = (c + math.cos(ang + 0.9) * inner, c + math.sin(ang + 0.9) * inner)
    d.line([p0, p1], fill=dark, width=w)
    for p in (p0, p1):  # round caps
        d.ellipse([p[0] - w / 2, p[1] - w / 2, p[0] + w / 2, p[1] + w / 2], fill=dark)

sizes = [16, 20, 24, 32, 40, 48, 64, 128, 256]
img.resize((256, 256), Image.LANCZOS).save(out, sizes=[(s, s) for s in sizes])
img.resize((512, 512), Image.LANCZOS).save(os.path.join(root, 'scripts', 'app_icon_preview.png'))
print('saved', out)
