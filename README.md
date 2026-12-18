# MyTune (iPhone)

An iPhone app that learns how you like your photos edited and then does it for you.

1. **Setup:** edit 3 test photos the way you like them (face, body, background). The app learns your style.
2. **Auto-edit:** every new photo gets your style straight away. Face, Body and Background can each be switched off.
3. **Touch-ups:** change any edit by hand, tap objects to erase them, and hold the photo to compare with the original.
4. **MyTune screen:** see the learned values as exact numbers (for example "Slim nose -20"), keep only the Face, Body or Background part, change any value by hand, or redo the 3-photo setup.
5. **Suggest:** in the Background tab, tap "Suggest a background idea" to get a lighting and background tip you can apply with one tap.

Everything runs on the phone (Apple's Vision and Core Image). No photo leaves the device and there are no per-photo AI costs.
On iPhones with Apple Intelligence (iOS 26+), the suggestion text is written by Apple's on-device AI. Other iPhones get a built-in tip.

## Edits in version 1

| Face | Body | Background |
|---|---|---|
| Smooth skin, brighten eyes, bigger eyes, whiten teeth, slim face, slim nose, slim neck, fuller lips, lip colour | Slim shoulders, slim arms, slim waist, bigger butt, longer legs | Brightness, warmth, contrast, colour, straighten angle, erase other people, erase clutter (tap), blur background |

## Run it on your iPhone

1. Install **Xcode** from the Mac App Store (free).
2. Open `PhotoAutoEdit.xcodeproj`.
3. Click the **PhotoAutoEdit** project at the top left, open **Signing & Capabilities**, and choose your Apple ID under **Team**. If the bundle ID is taken, change it to something unique, such as `com.yourname.autoedit`.
4. Plug in your iPhone, pick it at the top of the window, and press the ▶ button.

The first time, your iPhone may ask you to trust the developer. Go to Settings › General › VPN & Device Management to allow it.

## Known limits of version 1

- Erasing fills the gap from the surrounding area. This works well on plain backgrounds like sky, walls or grass, and looks blurry on busy ones.
- Face and body reshaping uses simple warps, so very strong settings can bend the background near the face or waist.
- Some features (erasing, body detection) need a real iPhone and don't work in the Simulator.
