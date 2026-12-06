# C80 Print

iPhone and Mac app to print shipping labels and other PDFs on a ByteCintia C80 A4 thermal printer over Bluetooth, straight from the iOS share sheet. No vendor app, no account.

On Vinted or Leboncoin: open the shipping label PDF, tap Share, pick **C80 Print**, tap **Imprimer**.

On the Mac (same app through Mac Catalyst): drop a PDF or an image on the window, click **Imprimer**.

## Install

Get it on TestFlight, for iPhone and Mac: https://testflight.apple.com/join/yds1gm3W

Install the TestFlight app from Apple, then open the link.

## Features

- Share extension for PDFs and images, with an exact 1-bit preview of what will print
- Finds the printer automatically (Bluetooth name `C80_XXXX_LE`; A80 and D80 untested, see Status)
- Darkness setting (light, medium, dark)
- Auto-rotates landscape pages, optional trimming of the blank space at the bottom of the page
- Reports an open cover or missing paper, and shows the battery level after printing
- In-app file picker and an A4 test page with rulers to check alignment

## Requirements

- iPhone on iOS 17 or later, with Developer Mode enabled (Settings > Privacy & Security > Developer Mode), or a Mac
- Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen)
- An Apple developer account (with a free account the app expires after 7 days)

## Build and install

```sh
xcodegen generate
open C80Print.xcodeproj
```

Set your own team in `project.yml` (`DEVELOPMENT_TEAM`) if you are not building with mine, select your iPhone or **My Mac (Mac Catalyst)** and run.

On first use:

1. Disconnect the vendor app (SharpFox) from the printer: it accepts only one Bluetooth connection at a time.
2. Open C80 Print, print the test page and allow Bluetooth access. The border should print whole.
3. If C80 Print is missing from the share sheet, scroll the app row to **More** and enable it.

The simulator has no Bluetooth, so printing can only be tested on a real iPhone or on the Mac.

## How it works

Each page is rendered at 203 dpi to the 1664-dot print head width (shrunk if needed so it fits on an A4 sheet, since the printer starts about 16 mm below the top edge), thresholded to 1 bit and sent as ESC/POS `GS v 0` bands inside the printer's `10 FF` job commands.

Over Bluetooth LE, data is written to `FF02` (service `FF00`) without response. The printer grants one credit per 244-byte packet on `FF03` and answers status queries on `FF01`. Sending only when a credit is available keeps the printer buffer from overflowing.

The protocol comes from the reverse-engineering notes of [BrentIO/a80-airprint-bridge](https://github.com/BrentIO/a80-airprint-bridge). The A80 is made by the same manufacturer as the C80 and uses the same Bluetooth bridge chip.

## Status

Tested on one C80 with Vinted shipping labels.

The app also looks for the A80 (`A80_...`, same maker and protocol as the C80) and the D80 sold as ByteCintia, GENAI or Luck Jingle (`DP_D80_...`, made by Xiamen Lujiang, which ends a job with `10 FF F1 45`). The models and their differences are in `PrinterModel` (`Shared/C80Job.swift`). The A80 is untested. On a D80 (model `DYD80`, firmware V1.5.2) the Bluetooth LE name and the FF00 service match what the app expects, and a full-width test page over USB showed that the C80 width (1664 dots, centered) fits on its paper; printing from the app itself is not tested yet. The D80's top offset and tear bar distance are unknown, so it uses the C80 values.

Not affiliated with ByteCintia, SharpFox or the printer manufacturer.
