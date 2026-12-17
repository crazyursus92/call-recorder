#!/usr/bin/env python3
"""Рисует варианты иконки: SVG 1024 и страницу для просмотра. Картинки делает Chrome (render.sh)."""
import math, os
HERE = os.path.dirname(os.path.abspath(__file__))

def squircle(c=512, a=412, n=5.0, k=180):
    pts = []
    for i in range(k * 4):
        t = 2 * math.pi * i / (k * 4)
        x, y = math.cos(t), math.sin(t)
        pts.append((c + a * math.copysign(abs(x) ** (2 / n), x), c + a * math.copysign(abs(y) ** (2 / n), y)))
    return "M" + "L".join(f"{x:.1f} {y:.1f}" for x, y in pts) + "Z"
SQ = squircle()

def bars(xs, hs, cy, w, fill, extra=""):
    return "".join(f'<rect x="{x - w/2:.1f}" y="{cy - h/2:.1f}" width="{w}" height="{h}" rx="{w/2}" fill="{fill}" {extra}/>' for x, h in zip(xs, hs))

def icon(bg, body, defs="", rim=0.55):
    return f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
<defs>
<linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">{"".join(f'<stop offset="{o}" stop-color="{c}"/>' for o, c in bg)}</linearGradient>
<linearGradient id="rim" x1="0" y1="0" x2="0.35" y2="1"><stop offset="0" stop-color="#fff" stop-opacity="{rim}"/><stop offset=".4" stop-color="#fff" stop-opacity=".04"/><stop offset="1" stop-color="#fff" stop-opacity="{rim*.45}"/></linearGradient>
<radialGradient id="glow" cx=".5" cy="0" r=".9"><stop offset="0" stop-color="#fff" stop-opacity=".28"/><stop offset="1" stop-color="#fff" stop-opacity="0"/></radialGradient>
<radialGradient id="rec" cx=".38" cy=".3" r=".8"><stop offset="0" stop-color="#ff7a6b"/><stop offset=".55" stop-color="#ff3b30"/><stop offset="1" stop-color="#e0201b"/></radialGradient>
<filter id="drop" x="-20%" y="-20%" width="140%" height="150%"><feDropShadow dx="0" dy="12" stdDeviation="14" flood-color="#000" flood-opacity=".3"/></filter>
<filter id="soft" x="-30%" y="-30%" width="160%" height="170%"><feDropShadow dx="0" dy="14" stdDeviation="16" flood-color="#06123a" flood-opacity=".28"/></filter>
<clipPath id="clip"><path d="{SQ}"/></clipPath>{defs}
</defs>
<path d="{SQ}" fill="url(#bg)" filter="url(#drop)"/>
<g clip-path="url(#clip)"><path d="{SQ}" fill="url(#glow)"/>{body}</g>
<path d="{squircle(a=409)}" fill="none" stroke="url(#rim)" stroke-width="6"/>
</svg>'''

# 1. Волна: звук звонка, в центре точка записи.
xs = [512 + d for d in (-264, -198, -132, 132, 198, 264)]
hs = [120, 250, 170, 170, 250, 120]
wave = icon([(0, "#5b8dff"), (.55, "#3f5bf6"), (1, "#3a2fd0")],
    f'<g filter="url(#soft)">{bars(xs, hs, 512, 40, "url(#w)")}<circle cx="512" cy="512" r="92" fill="#fff"/><circle cx="512" cy="512" r="66" fill="url(#rec)"/></g>',
    '<linearGradient id="w" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff"/><stop offset="1" stop-color="#dfe6ff"/></linearGradient>')

# То же для 16 и 32 px: четыре толстые полосы и крупная точка, без мелких деталей.
wave_small = icon([(0, "#5b8dff"), (.55, "#3f5bf6"), (1, "#3a2fd0")],
    f'{bars([212, 324, 700, 812], [210, 400, 400, 210], 512, 68, "#fff")}<circle cx="512" cy="512" r="122" fill="#fff"/><circle cx="512" cy="512" r="92" fill="#ff3b30"/>', rim=.3)

# 2. Разговор: два собеседника, в переднем облачке волна.
def bubble(x, y, w, h, r, tail):
    b = y + h
    if tail == "left":
        return (f"M{x+r} {y}H{x+w-r}A{r} {r} 0 0 1 {x+w} {y+r}V{b-r}A{r} {r} 0 0 1 {x+w-r} {b}H{x+r+34}"
                f"C{x+r+4} {b+44} {x+r-44} {b+62} {x+r-74} {b+62}C{x+r-48} {b+36} {x+r-42} {b+14} {x+r-44} {b-14}A{r} {r} 0 0 1 {x} {b-r}V{y+r}A{r} {r} 0 0 1 {x+r} {y}Z")
    return bubble_flip(x, y, w, h, r)
def bubble_flip(x, y, w, h, r):
    b = y + h; R = x + w
    return (f"M{x+r} {y}H{R-r}A{r} {r} 0 0 1 {R} {y+r}V{b-r}A{r} {r} 0 0 1 {R-r+44} {b-14}C{R-r+42} {b+14} {R-r+48} {b+36} {R-r+74} {b+62}"
            f"C{R-r+44} {b+62} {R-r-4} {b+44} {R-r-34} {b}H{x+r}A{r} {r} 0 0 1 {x} {b-r}V{y+r}A{r} {r} 0 0 1 {x+r} {y}Z")
fx = [300 + i * 58 for i in range(6)]
talk = icon([(0, "#3ddcc0"), (.5, "#17b3b8"), (1, "#0b7fa6")],
    f'<path d="{bubble_flip(414, 262, 396, 280, 120)}" fill="#fff" fill-opacity=".38" stroke="#fff" stroke-opacity=".5" stroke-width="4"/>'
    f'<g filter="url(#soft)"><path d="{bubble(214, 392, 462, 300, 130, "left")}" fill="url(#p)"/></g>'
    f'{bars(fx, [56, 120, 178, 96, 150, 64], 542, 30, "#0c8fae")}'
    f'<circle cx="716" cy="402" r="50" fill="url(#rec)"/>',
    '<linearGradient id="p" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff"/><stop offset="1" stop-color="#e6fbfb"/></linearGradient>')

# 3. Звук в текст: волна слева переходит в строки расшифровки.
tx = [268, 324, 380, 436]
lines = [(392, 250), (472, 190), (552, 250), (632, 140)]
text = icon([(0, "#ffffff"), (1, "#e4e8f0")],
    f'<g filter="url(#soft)">{bars(tx, [130, 290, 210, 340], 512, 34, "url(#a)")}</g>'
    + "".join(f'<rect x="506" y="{y-17}" width="{w}" height="34" rx="17" fill="{"#ff3b30" if i == 0 else "#2b3350"}" fill-opacity="{1 if i == 0 else .86 - i*.14}"/>' for i, (y, w) in enumerate(lines)),
    '<linearGradient id="a" gradientUnits="userSpaceOnUse" x1="0" y1="340" x2="0" y2="690"><stop offset="0" stop-color="#ff9f43"/><stop offset=".5" stop-color="#ff5a4f"/><stop offset="1" stop-color="#e83a8c"/></linearGradient>', rim=.9)

names = [("1-wave", "1. Волна и запись", wave), ("2-talk", "2. Разговор", talk), ("3-text", "3. Звук в текст", text)]
open(f"{HERE}/1-wave-small.svg", "w").write(wave_small)
for n, _, svg in names: open(f"{HERE}/{n}.svg", "w").write(svg)
cards = "".join(f'<section><h2>{t}</h2><div class="l"><img src="{n}.svg" width="300"><img src="{n}.svg" width="128"><img src="{n}.svg" width="64"><img src="{n}.svg" width="32"><img src="{n}.svg" width="16"></div><div class="d"><img src="{n}.svg" width="300"><img src="{n}.svg" width="128"><img src="{n}.svg" width="64"><img src="{n}.svg" width="32"><img src="{n}.svg" width="16"></div></section>' for n, t, _ in names)
open(f"{HERE}/preview.html", "w").write(f'<!DOCTYPE html><html lang="ru"><meta charset="utf-8"><title>Иконка CallRecorder</title><style>body{{font:16px -apple-system,"Helvetica Neue",sans-serif;margin:28px;background:#fff}}h2{{margin:8px 0}}section{{margin-bottom:20px}}div{{display:inline-flex;align-items:center;gap:18px;padding:16px;border-radius:18px}}.l{{background:#dfe6ee}}.d{{background:#20242c;margin-left:16px}}</style>{cards}</html>')
