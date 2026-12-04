<p align="center"><img src="Resources/AppIcon-preview.png" width="128" alt="Smelt icon"></p>

# Smelt

A small native macOS app that melts files down: it merges, compresses and splits PDFs and turns their pages into images, compresses, crops, rotates and resizes batches of images, and converts HEIC photos to JPG. Built with SwiftUI and PDFKit, with Liquid Glass controls on macOS 26+. It runs on macOS 14+ as a universal app (Apple Silicon and Intel) of about 5 MB, with no third-party dependencies.

<p align="center"><img src="docs/screenshots/compress-images.png" width="860" alt="Smelt compressing a batch of JPEG, PNG and HEIC images in dark mode"></p>

## Install

Download the DMG from [Releases](../../releases), open it, and drag **Smelt** to **Applications**.

The app isn't signed with an Apple Developer ID or notarized, so macOS blocks the first launch. To allow it, remove the quarantine flag macOS puts on downloaded apps by running this in Terminal:

```bash
xattr -dr com.apple.quarantine "/Applications/Smelt.app"
```

Or open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. After that it opens normally.

## Features

Switch tools from the ☰ menu next to the title: **PDF Tools → Merge, Compress, Split, To Images** and **Image Tools → HEIC to JPG, Compress, Crop, Resize**.

- A light/dark switcher in the window; the app follows the system until you choose.
- A Liquid Glass app icon that adapts to the Default, Dark, Clear and Tinted icon styles.
- Shortcuts: ⌘O add files, ⇧⌘O add folder, ⌘↩ runs the current tool.

### Merge

<img src="docs/screenshots/merge.png" width="720" alt="Merge PDFs with four files listed and page-size options">

- Add PDFs and images (PNG, JPEG, HEIC, TIFF, GIF, BMP, WebP) by drag and drop, with the Add Files button, or as a whole folder.
- Drag rows to reorder. Sort by name or reverse the order from the List menu.
- Set a page range for each file, e.g. `1-3, 5, 8-`, or `5-1` for reverse order.
- Asks for the password when a PDF is encrypted.
- **Keep original size**: copies pages as they are, so links and annotations survive.
- **Standardize page size**: scales each page to fit Letter, Legal, Tabloid, A3, A4, A5, B5 or a custom size, centered, in portrait or landscape. Content stays vector and the text stays selectable. In dark mode the bars around fitted pages are black.
- The gear icon switches units: in, mm, cm or pt.

### Compress

<img src="docs/screenshots/compress-pdf.png" width="720" alt="Compress PDF showing the savings for four PDFs">

- **Compression**: a DPI slider (72–300). The PDF is rewritten object by object: images shown above the chosen DPI are downscaled, but only when that makes them clearly smaller; every other image keeps its original bytes, and text, fonts, links, bookmarks and forms are carried over losslessly. Small objects are packed into compressed object streams, which alone often saves 40% on text-heavy PDFs. Images are re-encoded with the app's own JPEG encoder (4:2:0, per-image optimised Huffman tables, no restart markers), which makes noticeably smaller files than macOS's built-in encoder at the same quality; JPEGs stored at a needlessly high quality are re-encoded even when they don't need downscaling, if that saves at least 10%.
- **Adaptive** (on by default): picks a DPI for each PDF from its own image density, about half of it, between 120 and 200 DPI.
- **Mixed Raster Content (MRC)**: scanned text pages are rebuilt as a sharp 1-bit text layer over a low-resolution background, which can save a lot more on scans. Screenshots, charts and photos are detected and left to normal compression. Rebuilt pages lose any searchable text.
- Saves `name (compressed).pdf` next to the original or in a folder you choose. Originals are never changed, and a PDF that wouldn't get smaller isn't saved. Each file shows its saving in the list.

### Split PDF

<img src="docs/screenshots/split-pdf.png" width="720" alt="Split PDF with five PDFs split into page ranges">

- Add PDFs by drag and drop, with Add Files, or as a whole folder. Asks for the password when a PDF is encrypted.
- **Extract pages**: the pages you list, e.g. `1-3, 5, 8-`, are copied in that order into one new PDF.
- **Split into ranges**: each comma-separated range becomes its own PDF, so `1-4, 5-12, 13-` makes three.
- **Split every N pages** or **One PDF per page**.
- Type a range once in the options for every PDF, or give a PDF its own in its row. Each row shows how many files it will write.
- Pages are copied as they are, never re-rendered, so text, links, annotations and page sizes are kept. The new PDFs aren't password protected.
- Saves `name (pages 1-3).pdf`, `name (part 1).pdf` or `name (page 1).pdf` next to the original or in a folder you choose. Originals are never changed, and existing files are never overwritten.

### PDF to Images

<img src="docs/screenshots/pdf-to-images.png" width="720" alt="PDF to Images with five PDFs, page ranges and PNG at 150 DPI">

- Add PDFs by drag and drop, with Add Files, or as a whole folder. Asks for the password when a PDF is encrypted.
- Converts every page, or a range: one for every PDF in the options, or one per PDF in its row.
- **Format**: PNG (lossless) or JPEG, encoded with the app's own jpegli encoder at the quality you choose (50–100%).
- **Resolution**: 72–600 DPI, with 72, 150 and 300 presets (default 150). The options show the pixel size the first page will come out at.
- Pages are rendered as a PDF viewer shows them: crop box, page rotation and annotations applied, with antialiased text. Images are sRGB with the profile embedded and record their DPI.
- **Transparent Background** (PNG, off by default): leaves what the PDF doesn't paint transparent instead of white.
- Images are named `name p01.png`, `name p02.png`…, numbered with as many digits as the page count needs, and saved next to the original or in a folder you choose. Existing files are never overwritten. Pages render in parallel, a few at a time so memory stays bounded.
- **In a folder for each PDF** (under Save To, on by default): each PDF's images go into a new folder named after it, `name (images)`, next to the PDF or inside the folder you choose, so they don't mix with other files. Turn it off to save the images straight there.

### HEIC to JPG

<img src="docs/screenshots/heic-to-jpg.png" width="720" alt="HEIC to JPG with three photos and the conversion options">

- Add HEIC/HEIF photos or folders by drag and drop or with Add Files.
- Set the JPG quality (50–100%) and choose whether to keep the photo's metadata (date, location, camera).
- **Keep HDR**: HDR photos keep their gain map, so highlights stay bright on HDR displays. Turn it off for standard (SDR) JPGs.
- **Preserve Modification Date**: each JPG gets its original's modification and creation dates.
- **Trash Originals** (off by default): moves each HEIC to the Trash once its JPG has been written.
- **Show Photos in Finder**: selects the new JPGs in Finder when converting finishes.
- Save next to the originals or into a folder you choose. Existing files are never overwritten; a number is added instead (`IMG_0001 2.jpg`).
- Orientation and colour profile are preserved. Photos convert in parallel.

### Compress Images

Compresses images with the app's own Swift ports of proven open-source optimisers, instead of bundled binaries:

- **JPEG** (jpegoptim + jpegli): re-encoded with a port of Google's jpegli encoder (its quantisation tables, adaptive quantisation and zero-biased rounding), decoded with jpegli-style dequantisation, and written progressive or baseline, whichever is smaller. If that isn't smaller than the original, the JPEG is optimised losslessly instead (new Huffman tables, progressive scans, same pixels).
- **PNG** (pngquant + oxipng): reduced to a palette of up to 256 colours with a port of libimagequant's approach (perceptual colour space, median cut refined by its feedback loop and k-means, and Floyd–Steinberg dithering limited to areas that would otherwise band), then written with oxipng-style optimisation: palette ordering and row filters are tried, and the winner is compressed with the app's own near-optimal deflate.
- HEIC, HEIF, WebP, AVIF and BMP become JPEG (PNG if they have transparency); TIFF becomes PNG. GIFs and animated PNGs aren't supported.
- **Compression**: a 5–100 slider (default 30, which means JPEG quality 85 and a 256-colour PNG palette with no quality limit). Higher values lower the JPEG quality and shrink the PNG palette.
- **Metadata**: Keep all, Remove location, or Remove all (the default). Remove location takes out the GPS position and the city and country fields, and keeps camera details, dates and the rest. Remove all keeps only the colour profile, orientation and resolution. HDR gain maps in JPEGs aren't carried over.
- Saves `name (compressed).ext` next to the original or in a folder you choose. Originals are never changed, and an image that wouldn't get smaller isn't saved. Images compress in parallel.

### Crop Images

<img src="docs/screenshots/crop-images.png" width="720" alt="Crop Images with a 16:9 crop drawn on a photo, the zoom bar and rotate and flip buttons below it, and six cropped images in the filmstrip">

Crops the same area out of every image in the list: screenshots, scans, frames, photos.

- Add JPEG, PNG, HEIC, WebP, AVIF, BMP or TIFF images by drag and drop, with Add Files, or as a whole folder.
- Draw the area on any image: drag to draw it, drag inside to move it, drag a handle or edge to resize it. ← and → step through the images with the crop in place, and Delete removes one from the list.
- **Zoom** with the bar below the image (fit up to 800%), with + and −, or by pinching or ⌘-scrolling over the image; 0 fits it again. Scroll to move around a zoomed image, which shows at full resolution for pixel-exact edges.
- **Aspect ratio**: Free, Original, 1:1, 4:3, 3:2 or 16:9, turned portrait with the button beside them. Picking a ratio with no crop drawn selects the largest area of that shape.
- **X, Y, W, H** fields in pixels for exact values.
- **Rotate and flip** with the buttons below the image: 90° left or right, and mirror horizontally or vertically. Every image turns, and the crop turns with them; the arrow button undoes it all. With no crop drawn, the button reads **Save** and each image is saved whole, turned. Turned images are saved upright, with the EXIF orientation reset, so they look right even in apps that ignore it.
- **Images of other sizes**: keep the same size in pixels, attached to a corner, an edge or the centre you choose, or cover the same proportion of each image. Badges under the thumbnails show which images the crop will be trimmed to fit, or will miss and skip.
- **Lossless JPEG** (on by default): JPEGs are cropped, rotated and flipped without re-encoding, by moving their compressed 8×8 blocks as `jpegtran` does, so no quality is lost. To allow this, an edge that ends up on the left or top moves to the block grid, by up to 15 pixels (outwards, or inwards at the image's own edge). Turn it off to crop exactly and re-encode at quality 92.
- PNG, TIFF and BMP are cropped losslessly too, HEIC is re-encoded at high quality, and WebP becomes JPEG (PNG if transparent). Orientation and the colour profile are kept; HDR gain maps aren't.
- **Metadata**: Keep all (the default), Remove location, or Remove all, as in Compress Images. Kept EXIF has its size updated and its embedded thumbnail dropped, so Finder doesn't show the uncropped picture.
- Saves `name (cropped).ext` (or `(rotated)`, `(flipped)` with no crop) next to the original or in a folder you choose. Originals are never changed, and existing files are never overwritten.
- **Trash Originals** (off by default): moves each original to the Trash once its cropped copy has been written.

### Resize Images

<img src="docs/screenshots/resize-images.png" width="720" alt="Resize Images with six images resized to a 1920 px long edge">

Resizes a batch of images to one size.

- Add JPEG, PNG, HEIC, WebP, AVIF, BMP or TIFF images by drag and drop, with Add Files, or as a whole folder. Each row shows the size it will come out at, updated as you change the options.
- **Resize by** the long edge (default), width, height, a percentage, or to fit within a box, keeping each image's shape. Presets: 1080, 1920, 2048 and 3840 px; 25%, 50% and 75%; 1280 × 720, 1920 × 1080 and 3840 × 2160.
- **Enlarge Smaller Images** (off by default): images already smaller keep their own size. One that keeps its size and format isn't re-encoded: a JPEG is rewritten losslessly, anything else copied.
- Resampled with a Lanczos filter in linear light, so fine detail and thin bright lines keep their brightness rather than turning darker, as they do when resampling gamma-encoded values.
- **Format**: the original's (WebP and AVIF become JPEG, or PNG if transparent), JPEG, PNG or HEIC. **Quality** (85 by default) sets JPEG and HEIC; JPEG is encoded with the app's own jpegli encoder.
- **Metadata**: Keep all (the default), Remove location, or Remove all, as in Compress Images. Kept EXIF has its size updated and its embedded thumbnail dropped. HDR gain maps aren't kept.
- Saves `name (resized).ext` next to the original or in a folder you choose; **Trash Originals** and **Show Files in Finder** work as in the other tools. The resize settings are remembered.

## Build

```bash
./scripts/build.sh            # builds dist/Smelt.app
./scripts/build.sh --install  # builds and moves it into /Applications
./scripts/make_dmg.sh         # builds dist/Smelt <version>.dmg
```

Xcode builds against the latest SDK and compiles the layered Liquid Glass icon from `Resources/AppIcon.icon`. The Command Line Tools alone are enough too. In that case the script builds against the macOS 26.x SDK and the app falls back to the flat `AppIcon.icns`.

The icon artwork is generated by `scripts/make_icon.swift`.

## License

Smelt is free software, released under the [GNU General Public License v3.0](LICENSE): you can redistribute it and/or modify it under those terms. It comes with no warranty.

Copyright © 2026 Cojonesnaut.

The JPEG encoder and decoder include code ported from [jpegli](https://github.com/libjxl/libjxl) (part of libjxl), © the JPEG XL Project Authors, under a BSD-style license; its notice is kept in the source files it was ported into.
