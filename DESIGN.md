# Design

Identidad pinned by the Emily Natación brandbook (`~/Downloads/Brandbook Emily Natacion.pdf`). Aplica a las 7 páginas (`index.html`, `clases.html`, `contacto.html`, `entrenadora.html`, `solicitudes.html`, `comprobante-pedido.html`, `privacidad.html`). Product truth lives in `PRODUCT.md`.

## Logos (`assets/`)
- `logo-emily.webp`: purple wordmark, NATACIÓN in purple. Solo sobre fondos claros donde el contorno blanco no se necesita (nunca sobre blanco puro: sin contorno sobre blanco es mal uso, brandbook p.4).
- `logo-emily-blanco.webp`: original, NATACIÓN in white. Sobre agua `#00BDD6` y fondos oscuros.
- `logo-emily-sm.webp` / `logo-emily-blanco-sm.webp` (240×122): encabezados y pies. En ambos modos se usa el blanco-sm sobre el encabezado agua (claro) o superficie oscura (oscuro); el cambio con `<picture>` por modo se eliminó.
- `logo-emily-blanco.webp` (758×384): solo como imagen decorativa sobre el fondo agua de la tarjeta de la profe (`index.html`, `.teacher-photo`).
- `emily-kids.webp`: Emily Kids mascot logo. Only on things for children (kids band, "Emily Kids" badge on products for Niños, kids class cards).
- Iconos redondos oficiales (brandbook p.5, recortados de la pág. 5 a 300 dpi): `icono-192.png`, `icono-512.png`, `icono-180.png` (círculo EMILY sobre `#6A2C95`, modo claro) e `icono-oscuro-192/512/180.png` (círculo sobre `#00BDD6`, pestañas oscuras, vía `media="(prefers-color-scheme: dark)"` en el favicon). `icono-maskable-512.png`: círculo al 80 % sobre cuadrado `#6A2C95` (margen seguro, p.2).
- Never stretch, recolor the letters, or cover part of a logo (brandbook "usos no adecuados").

## Color tokens
| Token | Light | Dark | Use |
|---|---|---|---|
| `--bg` | #F3FBFD | #472796 | fondo de página (oscuro: morado profundo de marca) |
| `--surface` / `--tile` | #FFFFFF / #E3F6FA | #040205 | tarjetas y superficies |
| `--ink` | #040205 | #FFFFFF | texto |
| `--muted` | #5B5370 | #88B8E5 | texto secundario |
| `--line` | #D6EAF0 | #9C22C0 | bordes (≥3:1 en oscuro) |
| `--lila` | #6A2C95 | #9C22C0 | primary buttons (white text) |
| `--on-lila` | #FFFFFF | #FFFFFF | texto sobre lila |
| `--lila-ink` | #6A2C95 | #FFF2C1 | enlaces y acentos de texto |
| `--agua` | #00BDD6 | #00BDD6 | secondary buttons, wave lines, focus ring |
| `--agua-ink` | #00707F | #00CAF2 | texto sobre fondos agua |
| `--lila-soft` | #F2E8F8 | #6A2C95 | fondos suaves lila |
| `--agua-soft` | #DDF6F9 | #472796 | fondos suaves agua |
| `--on-accent` | #040205 | #040205 | texto sobre acentos claros |
| `--rosa` | #FF4DA4 | #FF4DA4 | Emily Kids, cart count, selection |
| `--rosa-ink` | #B0105F | #FF4DA4 | texto sobre fondos rosa |
| `--rosa-soft` | #FFE3F1 | #040205 | fondo suave rosa |
| `--hero-bg` | #00BDD6 | #2F41A0 | hero band (solo `index.html`) |
| `--hero-ink` | #040205 | #FFFFFF | texto del hero |
| `--hero-accent` | #472796 | #FFF2C1 | Playfair accent words in the hero |
| `--header-bg` | #00BDD6 | #040205 | encabezado y pie |
| `--header-ink` | #040205 | #88B8E5 | enlaces del encabezado y del pie |
| `--header-ink-hover` | #472796 | #FFF2C1 | hover de esos enlaces |

Todos los tonos oscuros salen solo de la paleta del brandbook (p.7), salvo el blanco neutro y los semánticos `--ok` / `--warn` / `--bad` con sus `-soft` (`#82D7A9/#163B2E`, `#F2CB70/#403519`, `#FDA29B/#402422` en oscuro), que son excepciones de accesibilidad, no colores de marca (mismo precedente que los `-ink` derivados en claro: `#00707F` y `#B0105F` no están en la paleta).

Todos los pares de texto se midieron ≥4.5:1 en ambos temas (2026-12-03, verificado por script): blanco sobre `#472796` 10.51:1, `#FFF2C1` sobre `#472796` 9.37:1, `#88B8E5` sobre `#472796` 5.02:1, `#00CAF2` sobre `#472796` 5.37:1, blanco sobre `#9C22C0` 6.17:1, `#FF4DA4` sobre `#040205` 6.74:1, `#040205` sobre `#00BDD6` 9.10:1, `#472796` sobre `#00BDD6` 4.63:1. Excepción: blanco sobre `--rosa` (`#FF4DA4`) da 3.07:1 y solo se usa en texto grande (`.pkg-badge`, 24 px/800, mínimo 3:1); en textos chicos sobre rosa va `#040205` (6.74:1, `.count`, `.btn-rosa`).

## Type
- Poppins 400–800 for everything, autoalojada en `assets/fonts/` con `font-display:swap` y respaldos con métricas ajustadas (`assets/marca.css`); headings 700–800, letter-spacing -0.02em.
- Párrafos en Poppins Medium (500), según brandbook p.10.
- Playfair Display italic only for short accent phrases inside headings (`h1 em`, `h2 em`), as the brandbook's "afirmación" style. Never a whole headline.

## Elements
- Wave: brand "icono/onda". Cyan wave line as section divider (`.rope`), white wave lines at the foot of the hero band.
- Header y footer: fondo agua `#00BDD6` en claro y superficie `#040205` en oscuro; logo blanco-sm en ambos modos. Bordes con `--header-ink` al 14 % y botones del encabezado con borde al 30 %.
- No eyebrow labels above headings. No decorative stripe textures.
