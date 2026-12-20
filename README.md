# AppZap

AppZap is a native uninstaller for Apple silicon Macs running macOS 15 or later. On first launch, it opens in a compact, fixed-size window labeled **Drop App Here**. In Light Mode, the workspace has a light gray background below the native title bar. Drop an application into the window, use the folder button in the toolbar, or press ⌘O. Review the application and related files, then click **Zap** to move the selected items to the Trash.

Use the toolbar's sidebar button to show or hide the searchable list of installed applications. The main window widens while the sidebar is open. AppZap remembers the sidebar state between launches. The refresh button beside **Applications** rescans the list.

AppZap looks in your Library folder for preferences, caches, support files, saved state, containers, scripts, logs, web data, and launch agents. It also looks in the Library folder shared by all users (`/Library`) for launch agents, launch daemons, privileged helper tools, support files, caches, preferences, and logs, and in the installer records (`/var/db/receipts`) for packages that installed the app. Items that match the app's bundle identifier are selected by default. Name matches, items from the same developer, shared app groups, support folders of background items, and installer packages that also installed other apps require manual selection. AppZap skips protected applications and asks you to quit a running app before removing its files.

Apps installed by the App Store or by an installer package belong to the system account (root), and so do the files in `/Library` and the installer records. The review shows **Needs an administrator password** under each of these items, and AppZap asks for the password once for all of them. After you enter it, a short script runs as root in a one-time launchd job, the way Sparkle installs updates that need an administrator. The script creates a folder named after the app, such as **Sublime Text (AppZap)**, in your Trash and moves the app and its system files into it. It stops launch daemons and launch agents before it moves their property lists; it stops a daemon only if root alone can change its property list, because launchd reads the job's name from that file. For an installer record, it copies the receipt into the folder and tells macOS to forget the package; Zap History shows it as **Removed from installer records**. Root reaches each item through the identity of the folder that holds it, not through its path, and moves it only if it is the same file AppZap scanned, so another program cannot redirect the move by swapping a folder for a link while the password dialog is open. If something else takes the item's place at the last moment, the script puts it back where it was. The folder in the Trash is writable only by root until the script ends and hands it to you, and if nothing moved, the script removes it. A job that runs longer than five minutes stops, and still hands the folder over. AppZap then confirms on disk that each item reached the folder. If it hands the app to Finder after moving some of the system files, Zap History keeps those moves. Files in your own Library still move to the Trash without a password. If you cancel the password dialog, AppZap leaves the app and its files in place.

If the administrator step cannot move the app, for example because the app is on a different disk than your Trash, or if macOS refuses to let AppZap move an app you could move yourself (as App Management can), AppZap falls back to Finder: it shows the steps and waits while you click **Show in Finder**, choose **File > Move to Trash**, and enter an administrator name and password. AppZap keeps a descriptor open on the app so it can tell where Finder put it, even under a new name or in another volume's Trash. Once the app is in a Trash folder, AppZap moves the related files you selected, and Zap History records the app as **Moved by Finder** with a link to it in the Trash. If the app goes to another folder instead, AppZap leaves the related files in place. If you already moved the app to the Trash before clicking **Zap**, AppZap finds it there and moves the related files. Click **Cancel** to leave the app and its files in place. Quitting AppZap during the wait records a cancel, and a zap that was cut off by a crash shows as **Interrupted** in Zap History.

A successful move plays the original zap sound and animates the ray gun. Open **AppZap > Settings** (⌘,) to preview or mute the sound. Your sound preference is saved between launches. AppZap follows the macOS appearance and Reduce Motion settings.

Click **History** or press ⌘Y to open the Zap History window. Select a zap to see its files and their outcomes, then select a file to see or copy its original path. Search by app name, path, or file category. If macOS reported a Trash location and the item is still there, you can reveal it in Finder. Zaps are stored locally in `~/Library/Application Support/com.motomatic.AppZap/History/`. Existing items in the Trash will appear in the history only if AppZap moved them after this feature was added.

## Build

Open `AppZap.xcodeproj` in Xcode and run the AppZap scheme, or build from the command line:

```sh
xcodebuild -project AppZap.xcodeproj -scheme AppZap -configuration Release -derivedDataPath build build
open build/Build/Products/Release/AppZap.app
```

The checked-in Xcode project can be regenerated from `project.yml` with `xcodegen generate`.

## Website releases and updates

Website builds use Sparkle for software updates. Choose **AppZap > Check for Updates…** to check manually, or use **Settings > Software Update** to control automatic checks. The release build checks the signed feed at `https://appzapuninstaller.com/updates/appcast.xml` and verifies the signed update before opening it.

Increment `CURRENT_PROJECT_VERSION` in `project.yml` for each release and regenerate the Xcode project. On the signing Mac, run `Scripts/stage_release.sh /path/to/sparkle/bin` with the Sparkle tools for the version pinned in `project.yml`. The script uses the AppZap Sparkle key in the login Keychain and the Developer ID application certificate. Set `APPZAP_NOTARY_PROFILE` to a `notarytool` Keychain profile, or supply `ASC_KEY_PATH`, `ASC_KEY_ID`, and `ASC_ISSUER_ID` for Apple notarization.

The script signs and notarizes AppZap, staples its ticket, and writes the signed appcast and versioned ZIP to the staging `updates/` directory. Publish that directory on the website and point the download link to the versioned ZIP. Keep any earlier archive already linked from the website available while the new release propagates.

## Check and regenerate assets

```sh
./Scripts/check.sh
python3 Scripts/generate_zap.py
swift Scripts/generate_icon.swift
swift Scripts/generate_web_assets.swift
```

The scanner and history checks use temporary fixtures. The sound generator writes the bundled 48 kHz stereo WAV. The icon generator uses the ray gun render in `Artwork/AppZapRayGun.png` for the Dock and Finder icon, with a shaded amber disc behind it. It also generates the transparent ray gun artwork for the zap animation.

The web asset generator uses the same render with a flat amber disc for the website logo and the 16, 32, and 48 pixel favicon in `Artwork/Web/`.

The product website is [appzapuninstaller.com](https://appzapuninstaller.com/).

## License

AppZap is free and open source under the [MIT License](LICENSE).
