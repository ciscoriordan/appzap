import Foundation

// Moves items that the current user cannot move, such as apps owned by root and files in /Library,
// after one administrator password. A short shell script runs as root (see PrivilegedJob). It
// creates a new folder in the user's Trash, moves the items into it, stops launchd jobs before
// their property lists move, and tells macOS to forget installer receipts after copying them into
// the folder.
//
// Root never follows a path the user could change while the script runs:
// - The script works from inside the new folder and checks that it is in the Trash folder AppZap
//   measured (by device and inode). It then makes the folder writable only by root and refuses any
//   name that already exists there, so nothing planted in it can redirect a move or a copy.
// - It reaches each item through its parent folder's device and inode (/.vol/DEVICE/INODE/NAME),
//   so swapping a folder on the way to the item for a link changes nothing. The item itself must
//   still have the device and inode it had when AppZap scanned it.
//
// AppZap then checks every result on disk. A launchd job's output goes nowhere, and apps without
// Full Disk Access cannot read files inside the Trash, so what the script prints is only for people
// running it by hand.
struct AdminMove: Sendable {
    struct Request: Sendable {
        let prompt: String
        let script: String
        let arguments: [String]
        // The new folder in the Trash, which the script makes and gives to the user when it ends.
        var folder: URL?

        // The command line for /bin/sh, with every argument in single quotes. The checks run it.
        var command: String {
            (["/bin/sh", "-c", script, "appzap"] + arguments).map(AdminMove.shellQuoted).joined(separator: " ")
        }
    }

    enum Outcome: Sendable {
        // The script ran to its end, or stopped; the disk tells what happened.
        case finished
        case canceled
        // The script did not run.
        case failed(String)
        // The script may still be running.
        case unfinished(String)
    }

    typealias Runner = @Sendable (Request) -> Outcome

    var run: Runner
    var launchctl = "/bin/launchctl"
    var pkgutil = "/usr/sbin/pkgutil"
    var chown = "/usr/sbin/chown"
    var receipts = "/private/var/db/receipts"
    // Whether AppZap moves the item as root. Receipts always need root.
    var needsAdministrator: @Sendable (ReviewItem) -> Bool = { item in
        item.kind == .receipt || UninstallScanner.requiresAdministrator(at: item.url)
    }
    // Stops a user launch agent before it moves, so it does not keep running from the Trash.
    var stopUserJob: @Sendable (URL) -> Void = AdminMove.bootOutUserJob

    static let system = AdminMove(run: PrivilegedJob.runner)

    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // Package identifiers are reverse domain names. Anything else is refused before it reaches the
    // script, and the script checks again.
    static func isPackageIdentifier(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix(".") && value.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2E || byte == 0x5F || byte == 0x2D
        }
    }

    // Arguments: the user ID, the Trash folder's device and inode, the Trash folder and the new
    // folder's name. A script that fails here prints "setup trash" or "setup folder" and moves
    // nothing. The new folder must be the empty folder the script just made on the Trash's own
    // volume, and the script strips its flags and access control list before it checks owner, mode,
    // flags, list and entry count together, so nothing can be added to it but by root. When the
    // script ends, even when it is stopped, it gives the folder to the user, so the user can tidy
    // it (the moved items keep their owners), or removes the folder if nothing went into it.
    var setup: String {
        let chown = Self.shellQuoted(chown)
        return """
        umask 022
        uid=$1 trash_id=$2 trash=$3 folder=$4
        shift 4
        me=$(/usr/bin/id -u)
        case $folder in ''|.|..|*/*) echo "setup folder"; exit 0 ;; esac
        cd -P -- "$trash" 2>/dev/null || { echo "setup trash"; exit 0; }
        [ "$(/usr/bin/stat -f %d:%i .)" = "$trash_id" ] || { echo "setup trash"; exit 0; }
        /bin/mkdir -m 755 -- "./$folder" 2>/dev/null || { echo "setup folder"; exit 0; }
        cd -P -- "./$folder" 2>/dev/null || { echo "setup folder"; exit 0; }
        [ "$(/usr/bin/stat -f %d:%i ..)" = "$trash_id" ] || { echo "setup folder"; exit 0; }
        [ "$(/usr/bin/stat -f %d:%u .)" = "${trash_id%%:*}:$me" ] || { echo "setup folder"; exit 0; }
        /usr/bin/chflags 0 . 2>/dev/null && /bin/chmod -N . 2>/dev/null && /bin/chmod 755 . 2>/dev/null \\
          || { echo "setup folder"; exit 0; }
        [ "$(/usr/bin/stat -f %d:%u:%Lp:%f:%l .)" = "${trash_id%%:*}:$me:755:0:2" ] \\
          && [ "$(/bin/ls -lde . | /usr/bin/wc -l)" -eq 1 ] || { echo "setup folder"; exit 0; }
        self=$(/usr/bin/stat -f %d:%i .)
        chown_tool=\(chown)
        trap '"$chown_tool" "$uid" . 2>/dev/null; cd -P .. 2>/dev/null \\
          && [ "$(/usr/bin/stat -f %d:%i .)" = "$trash_id" ] \\
          && [ "$(/usr/bin/stat -f %d:%i -- "./$folder" 2>/dev/null)" = "$self" ] \\
          && /bin/rmdir -- "./$folder" 2>/dev/null' EXIT
        trap 'exit 143' TERM HUP INT
        """
    }

    // After the setup arguments, five per item: operation; the parent folder's device and inode
    // (empty for receipts); the item's name in that folder (the package identifier for receipts);
    // its name in the new folder; and its own device and inode. It prints one line per item:
    // "ok INDEX" or "fail INDEX REASON". A failed application stops the script, because AppZap
    // moves an app's files only after the app.
    //
    // An item first moves to a staging name in the new folder, where only root can write, and gets
    // its own name only if it is still the object AppZap scanned. Otherwise the script puts it back
    // in its folder. launchd reads a job's label from its property list, so the script stops a
    // system job only when root alone can write the list, as launchd itself requires.
    var script: String {
        let receipts = Self.shellQuoted(receipts)
        let launchctl = Self.shellQuoted(launchctl)
        let pkgutil = Self.shellQuoted(pkgutil)
        return setup + "\n" + """
        taken() { [ -e "$1" ] || [ -L "$1" ]; }
        root_only() {
          [ "$(/usr/bin/stat -f %u -- "$1" 2>/dev/null)" = "$me" ] || return 1
          case $(/usr/bin/stat -f %Lp -- "$1") in *[2367]?|*?[2367]) return 1 ;; esac
          [ "$(/bin/ls -led -- "$1" | /usr/bin/wc -l)" -eq 1 ]
        }
        i=-1
        while [ $# -ge 5 ]; do
          i=$((i + 1))
          op=$1 parent=$2 base=$3 name=$4 stamp=$5
          shift 5
          case $name in ''|.|..|*/*) printf 'fail %s name\\n' "$i"; [ "$op" = app ] && exit 0; continue ;; esac
          if [ "$op" = receipt ]; then
            case $base in ''|.*|*[!A-Za-z0-9._-]*) printf 'fail %s identifier\\n' "$i"; continue ;; esac
            if taken "./$name.plist" || taken "./$name.bom"; then printf 'fail %s name\\n' "$i"; continue; fi
            [ "$(/usr/bin/stat -f %d:%i -- \(receipts)/"$base.plist" 2>/dev/null)" = "$stamp" ] \\
              || { printf 'fail %s changed\\n' "$i"; continue; }
            /bin/cp -p -- \(receipts)/"$base.plist" "./$name.plist" 2>/dev/null || { printf 'fail %s copy\\n' "$i"; continue; }
            if [ -e \(receipts)/"$base.bom" ]; then
              /bin/cp -p -- \(receipts)/"$base.bom" "./$name.bom" 2>/dev/null \\
                || { /bin/rm -f -- "./$name.plist"; printf 'fail %s copy\\n' "$i"; continue; }
            fi
            if ! \(pkgutil) --forget "$base" >/dev/null 2>&1; then
              /bin/rm -f -- "./$name.plist" "./$name.bom"
              printf 'fail %s forget\\n' "$i"
              continue
            fi
            printf 'ok %s\\n' "$i"
            continue
          fi
          case $parent in *[!0-9:]*|:*|*:|*:*:*|'') printf 'fail %s name\\n' "$i"; [ "$op" = app ] && exit 0; continue ;; esac
          case $base in ''|.|..|*/*) printf 'fail %s name\\n' "$i"; [ "$op" = app ] && exit 0; continue ;; esac
          staging="./.appzap-$i"
          if taken "./$name" || taken "$staging"; then printf 'fail %s name\\n' "$i"; [ "$op" = app ] && exit 0; continue; fi
          home="/.vol/${parent%%:*}/${parent#*:}"
          source="$home/$base"
          if [ "$(/usr/bin/stat -f %d:%i -- "$source" 2>/dev/null)" != "$stamp" ]; then
            printf 'fail %s changed\\n' "$i"
            [ "$op" = app ] && exit 0
            continue
          fi
          case $op in
            daemon) root_only "$source" && \(launchctl) bootout system "$source" >/dev/null 2>&1 ;;
            agent) \(launchctl) bootout "gui/$uid" "$source" >/dev/null 2>&1 ;;
          esac
          if ! error=$(/bin/mv -h -n -- "$source" "$staging" 2>&1) || ! taken "$staging"; then
            printf 'fail %s move %s\\n' "$i" "$(printf '%s' "$error" | /usr/bin/tr '\\n' ' ')"
            [ "$op" = app ] && exit 0
            continue
          fi
          if [ "$(/usr/bin/stat -f %d:%i -- "$staging" 2>/dev/null)" != "$stamp" ]; then
            # Something else took the item's place after the check. Put it back where it was.
            /bin/mv -h -n -- "$staging" "$source" 2>/dev/null
            taken "$staging" && /bin/mv -h -n -- "$staging" "$home/$base (AppZap restored $i)" 2>/dev/null
            printf 'fail %s changed\\n' "$i"
            [ "$op" = app ] && exit 0
            continue
          fi
          /bin/mv -h -n -- "$staging" "./$name"
          printf 'ok %s\\n' "$i"
        done
        """
    }

    static let bootOutUserJob: @Sendable (URL) -> Void = { url in
        let process = Process()
        process.executableURL = URL(filePath: "/bin/launchctl")
        process.arguments = ["bootout", "gui/\(getuid())", url.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // A job that is not loaded makes launchctl fail, which is fine.
        guard (try? process.run()) != nil else { return }
        process.waitUntilExit()
    }
}
