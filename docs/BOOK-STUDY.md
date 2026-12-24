# Study: scanning bound music scores

Cendatur could photograph a bound score from above while the user turns the
pages, then flatten each page in software. The hard part, undoing the curve
of the page, looks solvable to well under a printed line's thickness, because
music comes with its own measuring grid: the staves.

The flattener and camera support are now in the app; see
[What was built](#what-was-built). They've been tested in simulation only. No
real score has been photographed yet, and that is the next step.

## Recommendation

1. **Fit the page's shape in 3D from its staves.** Don't use a general
   document-dewarping network. On books, the best published one is off by
   several millimetres; the staff fit was off by about 0.02 mm in simulation.
2. **Use a camera on a stand, one page per shot.** A 24-megapixel camera on
   USB gives about 470 dpi. An iPhone running Cendatur is the easiest start.
3. **Calibrate the lens once per setup.** An uncorrected lens was the largest
   error we found that the fit can't detect by itself.
4. **Skip the ScanSnap SV600 and CZUR scanners** as first targets. Neither
   gives us better pixels, and both need reverse engineering.

## Why staves are enough

On the flat page, every staff line is straight, all are parallel, and bar
lines cross them at right angles. In the photo they bend only because the page
does.

They also measure depth. The staves span about 275 mm of the page's height. Where
the paper is nearer the camera, that span looks larger. A 24-megapixel photo
of a spread shows it across some 3,300 pixels, so finding lines to 0.2 pixel
gives the paper's height to better than 0.1 mm in each column of the photo.
The curve of the page follows, and from it the true distance along the paper.

That last step is what matters. Straightening the staves alone looks right at
first glance, but leaves notes near the binding squeezed together.

## The model

| Part | What it covers | Unknowns |
|---|---|---|
| Lens | Focal length, optical centre, radial distortion | Fixed by calibration |
| Camera pose | Tilt, roll, sideways position | 3 |
| Page curve | Direction of the paper at 14 distances from the spine, closer together near it | 14 |
| Ruling angle | The page bends about a line not quite parallel to the spine | 1 |
| Taper | The page is more open at one end (a cone, not a cylinder) | 1 |

Each surface the model can describe is paper bent without stretching, so
lengths on the page stay true. The fit adjusts the unknowns until staff lines
come out level and bar lines upright. It then maps the photo to the flat page
in **one resampling**, so fine lines are softened only once.

Absolute scale isn't visible in one photo. It has to come from the camera's
height, a ruler in the frame, or the paper size.

## What we measured

A throwaway Swift simulation photographed a synthetic 228 × 305 mm page with
twelve staves. The page rose 19 mm from the spine, seen at 311 dpi.
Errors are over the printed area, in mm, after aligning position, rotation and
scale. A staff line is roughly 0.14 mm thick.

| Method | Across, RMS | Down, RMS | Worst |
|---|---|---|---|
| Best possible flat-page (perspective) correction | 0.258 | 0.306 | 2.33 |
| Staves levelled perfectly, widths left as seen | 0.467 | 0.000 | 1.62 |
| Cylinder fit | 0.007 | 0.003 | 0.09 |

Then we made the page or the camera less ideal:

| Condition | Across, RMS | Down, RMS | Worst |
|---|---|---|---|
| Rulings 1.5° off the spine, model assumes 0° | 0.144 | 0.178 | 0.73 |
| Same, angle fitted | 0.004 | 0.003 | 0.03 |
| Page about 15% more open at one end, cylinder with angle | 0.019 | 0.022 | 0.22 |
| Same, taper fitted | 0.005 | 0.005 | 0.05 |
| Same, plus 0.3 mm of paper cockle | 0.040 | 0.023 | 0.22 |
| Lens distortion ignored (about 0.9% at the corner) | 0.112 | 0.073 | 0.35 |
| Focal length 5% wrong | 0.026 | 0.022 | 0.11 |
| Focal length fitted from the page | 0.008 | 0.007 | 0.05 |

These use 0.2 pixel of detection noise and average three random pages. The
camera rows use rulings 1.5° off, with the angle fitted.

- **The fit can't see a bad lens calibration.** Ignoring distortion left the
  staves just as straight (a residual of 0.19 pixel against 0.18) while the page
  was wrong by up to 0.35 mm. A good residual is not proof of a good page.
- **Cockle is the floor.** Smoothing out what was left on the staves
  improved the vertical error (0.023 to 0.016 mm in a similar trial) but not
  the horizontal one.

### From pixels

The end-to-end test rendered a photo with notes, stems, beams, uneven light,
sensor noise, lens distortion, skewed rulings, taper and 0.15 mm of cockle.
Simple line tracking found 11 of 12 staves and 32 bar lines. The result was off
by **0.020 mm across and 0.010 mm down (RMS), 0.11 mm at worst**. One pixel at
300 dpi is 0.085 mm. The whole test took under 5 seconds of processor time on
one thread, rendering included.

![Part of the simulated photo beside the flattened result: the staves bend and crowd toward the binding on the left, and are straight and evenly spaced on the right](book-study-flattened.avif)

### What the simulation doesn't show

- Most trials bend the page with the same family of shapes we fit. Cockle is
  the only effect outside it. Real paper will do worse.
- The staves were perfectly straight. Old engraved plates may not be.
- Focus blur, glare, show-through, fingers and handwriting weren't modelled.
- The outer margin and the inner 14 mm have no staves, so the shape there is
  extrapolated.

## Why not a neural network

Published methods work on small images and are scored on whether text can be
read, which is a much looser target.

| Method | Works on | Mean error (LD) |
|---|---|---|
| [BookNet](https://arxiv.org/abs/2601.21938) (January 2026), made for open books | 288 × 288 input | 12.4 px on 100 real books |
| [UVDoc](https://arxiv.org/abs/2302.02887) | 488 × 712 input, 31 × 45 grid | 16.2 px on the same books; 6.8 px on single sheets |
| [DvD](https://arxiv.org/abs/2505.21975) (2025), diffusion | 64 × 64 coordinates | 6.6 px on single sheets |

LD is measured after scaling the picture to 598,400 pixels in all. For a score
spread that is about 0.5 mm per pixel, so BookNet's 12.4 pixels is around
**6 mm**. LD also counts overall shift and scale, so the bending error alone is
smaller, but it isn't a hundred times smaller.

The coarse grid isn't the problem. A perfect 31 × 45 grid would be good to
0.016 mm in our test. The predictions are what fall short.

A network could still help *find* staves on stained or faint pages, with the
geometry left to the fit.

### Earlier work on music

- [Smude](https://github.com/sonovice/smude) is the closest. It finds staff
  and bar lines with a network (a 348 MB download), then fits a cylinder after
  Meng et al.,
  [Metric Rectification of Curved Document Images](https://doi.org/10.1109/TPAMI.2011.151)
  (2012). It works from one casual phone photo, so it has no
  calibrated lens. GitHub doesn't recognise its licence, so read it for ideas
  and take no code until that's checked.
- [Muskew](https://github.com/BreezeWhite/muskew) (MIT) levels the staves but
  corrects only the vertical direction. That is the second row of our first
  table.

## Capture

### Resolution

[IMSLP](https://imslp.org/wiki/IMSLP:Scanning_music_scores) asks for at least
600 dpi in black and white. A
[2002 study](https://archives.ismir.net/ismir2002/paper/000036.pdf) found
600 dpi enough for nearly all notation and 300 dpi for larger print, and
advised three pixels across the smallest detail.

The curve costs resolution near the binding, where the paper turns away from
the camera. Pixels per inch along the staff, in the simulated book:

| Distance from the spine | 5 mm | 14 mm | 25 mm | 40 mm | 115 mm | 215 mm |
|---|---|---|---|---|---|---|
| 24 MP, whole spread, camera over the spine | 201 | 272 | 306 | 319 | 315 | 307 |
| 24 MP, one page, camera over that page | 210 | 345 | 425 | 466 | 479 | 463 |
| 24 MP, one page, camera over the *facing* page | 392 | 472 | 499 | 497 | 465 | 444 |

So look at each page from across the book. That gives about a third more detail
where the print starts and nearly double right at the binding. It takes two cameras, or shooting all right-hand pages and then all
left-hand ones. Dewarping can't recover detail the camera never saw.

### Focus

In the simulated book the printed area varies about 9 mm in height. By our
calculation, a full-frame camera at f/8 keeps that within about one pixel of
blur when focused on the middle. A phone's wide lens can't stop down and would
blur by nearly two of its 48-megapixel pixels, assuming a typical f/1.8 lens
and 1.2 µm pixels. A thick book is worse. Two shots at different focus would
fix it.

### Flatten what you can

A sheet of clear acrylic on the page, or a V-shaped cradle that opens the book
only 100–120°, removes most of the curve before software sees it. Both slow
down page turning, and acrylic needs lights off to the sides to avoid glare.
Keep them optional. The model handles flatter pages without changes.

## Which device

| Device | Pixels | Control | Verdict |
|---|---|---|---|
| iPhone running Cendatur | 8064 × 6048 on recent models; about 620 dpi nominal for one page, less in real detail | AVFoundation, in our own app | **Start here** |
| USB camera (Canon, Nikon, Sony) | 24 MP and up; about 470 dpi for one page | ImageCaptureCore on the Mac | **Best quality** |
| iPhone as the Mac's camera (Continuity) | Not documented; ask the device | AVFoundation | Good for preview; check before relying on it |
| ScanSnap SV600 | 285–218 × 283–152 dpi optical | Unsupported by SANE | No |
| CZUR ET24 Pro | 24 MP, 320 dpi | Reportedly a standard USB camera, but only at preview size | No |

**iPhone.** From the iOS 27.3 SDK headers:

- Per-photo lens calibration arrives only when two or more cameras shoot
  together with distortion correction off. Don't count on it for the
  full-size photo.
- Video frames can carry the focal length and optical centre.
- Lock focus, exposure and white balance for the whole book, and calibrate
  from a printed target.

**USB camera.** `requestTakePicture` is Mac-only and works when the camera
reports `ICCameraDeviceCanTakePicture`. The current header says the older
"enable tethering" step is no longer needed. Not every camera reports it: a
[developer reported](https://developer.apple.com/forums/thread/748599) that a
Canon EOS 60D didn't. For those there is `requestSendPTPCommand`, which means
per-brand commands. None of the calibration interfaces exist on the Mac, so
our own calibration is required.

**SV600.** Its [optical resolution](https://www.pfu.ricoh.com/global/scanners/scansnap/sv600/index.html)
is under 300 dpi everywhere, and it takes books up to 30 mm thick. SANE lists it
(`0x04C5:0x128E`) as unsupported, saying it needs "some gymnastics", with a
second USB vendor ID. A SANE developer
[wrote in 2014](https://alioth-lists.debian.net/pipermail/sane-devel/2014-July/032495.html)
that it speaks a modified form of the Fujitsu protocol, so our USB driver
might be a head start if someone lends us one.

## Turning pages by hand

The user should only have to turn pages.

1. Watch the preview. Movement means a page is being turned.
2. When the picture has been still for about half a second and no hand covers
   the page, take the photo and play a sound.
3. Compare staff positions with the last page. If they match, nothing was
   turned, so drop the photo.
4. Read the page numbers. A gap means two pages turned together; say so
   immediately, while the book is still open there.
5. Fit in the background. If the residual is high or few staves were found,
   ask for that page again.

Space bar, a foot pedal or a Shortcut should trigger it too.

## Pages without enough staves

Title pages, prefaces and photographs need a fallback, in this order:

1. Text baselines, which give the same kind of constraint with more noise.
2. The page's top and bottom edges.
3. The shape of the previous page on the same side. A book changes slowly from
   one page to the next. This is also the best starting point for every fit.

## Fitting it into Cendatur

- **Source.** A camera batch can send the `BatchEvent`s the drivers already
  send (`ScannerLink.swift`), so the page grid, undo, naming and saving stay
  as they are.
- **Processing.** Flattening goes first in `startProcessing`
  (`ScannerEngine.swift`). For camera pages it replaces cropping and
  straightening. Text recognition and tone follow as now.
- **Resolution.** That function takes dpi from Settings. Camera pages need
  their own value per page.
- **Cropping.** `PageGeometry.contentBounds` expects the scanner's light gray
  backing, so it won't find a book on a desk.
- **Paper sizes.** Add common score sizes, such as 9 × 12 in.
- **Light.** `PageTone` stretches the whole page by one curve. Camera pages
  need the shading divided out first.
- **Dependencies.** None. The prototype used only system frameworks.
- **Permissions.** Camera entitlement and usage text on both platforms.

## What was built

The app follows the plan above, with these differences:

- **The lens isn't calibrated.** The focal length comes from the photo, or is
  fitted when the photo doesn't say. Lens distortion isn't corrected.
- **The curve has 19 points**, not 14.
- **Scale** comes from the book size you choose, or from staves taken to be
  7 mm high.
- **Pages with fewer than three staves** stay as photographed. None of the
  fallbacks above is built.
- **Page numbers aren't read**, so two pages turned together go unnoticed.
- **Sony cameras** are driven with their own commands, not
  `requestTakePicture`. Canon and Nikon aren't supported.

Errors on simulated photos, in mm. The simulator shares no code with the
flattener, and its page's curve isn't drawn from the model:

| Photo | Down, RMS | Across, RMS | Worst |
|---|---|---|---|
| Camera straight above | 0.012 | 0.021 | 0.04 |
| Camera tilted and turned, paper rippled | 0.021 | 0.058 | 0.19 |
| Tilted, focal length unknown (two trials) | 0.089, 0.139 | 0.094, 0.146 | 0.25, 0.44 |
| 1080p webcam, focal length unknown | 0.046 | 0.133 | 0.31 |

An unknown focal length is the largest error here. Phones and most cameras
record it; webcams don't.

## Next steps

| Step | Done when |
|---|---|
| Photograph ten pages from three real scores, including a thick one and an old one | Staves straight within 0.1 mm, and widths agree with a flatbed scan within 0.2 mm |
| Take a photo with a Sony camera | A 40-page score without touching the camera |
| Calibrate each camera from a printed target | A flat printed grid comes back within 0.05 mm |
| Use text lines or the last page's shape where there are few staves | Title pages come out flat |

The first step decides the rest. Comparing widths with a flatbed scan matters
most, since straight staves alone don't prove the page is right.

## Open questions

1. How far does real paper depart from the model? If cockle is over about
   0.3 mm, consider a second photo from another angle.
2. How straight are staves on 19th-century plates?
3. What does Continuity Camera report for `supportedMaxPhotoDimensions`?
4. Does the sandboxed app reach a USB camera with its present entitlements?
5. How much real detail is in a 48-megapixel iPhone photo of 0.14 mm lines?

## Sources we couldn't read

Meng's papers, the CZUR review and the Apple forum thread refused automated
access. What we say about those comes from abstracts, search excerpts or
Smude's code. Check them before building on them.
