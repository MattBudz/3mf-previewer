# 3MF Previewer

See your 3MF files in the macOS Finder, without opening them in a slicer.

![A 3D boat model on a grid, as the preview shows it in light and dark mode](docs/preview.png)

- **3D preview:** select a 3MF file and press Space, or use the Finder preview pane. Drag to rotate. Scroll or pinch to zoom.
- **Icons:** Finder shows a picture of the model instead of a generic icon.
- **Colors:** filament colors and painted colors from Bambu Studio and OrcaSlicer.
- **Private:** the app has no network access and only reads the files that you preview.

Requires macOS 12 or later, on an Intel or Apple silicon Mac.

## Install

1. Download the `.dmg` file from the [latest release](../../releases/latest).
2. Open it and drag **3MF Previewer** to the **Applications** folder.
3. Open **3MF Previewer** from Applications. macOS says that it cannot check the app. Click **Done**. Do not click Move to Trash.
4. Allow the app to open:
   - **macOS 15 and later:** open **System Settings > Privacy & Security** and scroll down. Next to the message about 3MF Previewer, click **Open Anyway** and confirm.
   - **macOS 12 to 14:** in Applications, hold Control and click **3MF Previewer**. Choose **Open**, then click **Open** again.
5. The app shows a message that it is installed. Click **OK**.

You need steps 3 and 4 only once. They are necessary because the app is not registered with Apple, which costs a yearly fee. If you prefer, read the code and [build the app yourself](#build-from-source).

Keep the app in Applications. macOS loads the previews from it.

## If you see no preview

1. Open **System Settings > General > Login Items & Extensions > Quick Look** and turn on **3MF Previewer**. On macOS 13 and 14, look under **Privacy & Security > Extensions > Quick Look**. On macOS 12, open **System Preferences > Extensions > Quick Look**.
2. Restart Finder: hold Option, right-click the Finder icon in the Dock, and choose **Relaunch**.
3. Another app may use its own type name for 3MF files. Run this command in Terminal and [open an issue](../../issues) with the result:

   ```bash
   mdls -name kMDItemContentType /path/to/your/file.3mf
   ```

## Uninstall

Move **3MF Previewer** from Applications to the Trash.

## Limits

- The grid shows where the bottom of the model is. It is not the size of your print bed.
- Plates are shown close together, so the distance between them is not real.
- Modifiers, negative parts and support blockers are hidden. Negative parts are not cut out of the model.
- Objects that are set to not print are shown too.
- Models with more than 256 colors are shown with fewer colors.
- Models with more than 10 million triangles are not shown in 3D.
- PrusaSlicer models appear without their filament colors.
- Very dark colors look slightly lighter, so that they stay visible in dark mode.

## Build from source

Requires Xcode. There are no other dependencies.

```bash
./build.sh install   # Build for this Mac and install in ~/Applications
./build.sh release   # Build for all Macs and create the .dmg file
./build.sh tool      # Build build/render3mf, which renders a 3MF file to a PNG
```

The preview uses two undocumented parts of Quick Look so that you can rotate models in the Finder preview pane. See `PreviewViewController.swift`.

## License

[MIT](LICENSE)

The boat in the picture is [3DBenchy](https://www.3dbenchy.com) by Creative Tools, licensed under [CC0 1.0](https://www.3dbenchy.com/license/).
