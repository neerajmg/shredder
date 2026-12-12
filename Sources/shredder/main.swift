import Darwin
import Foundation
import ShredKit

let version = "0.1.0"

let usage = """
shredder \(version): delete files so they can't be recovered, and say honestly how sure that is.

USAGE
  shredder <command> [options]

COMMANDS
  inspect <path>...      Show where items live, how they would be shredded and how sure the result is
  shred <path>...        Shred files and folders (asks for confirmation)
  copies <path>...       Look for copies that survive deletion (snapshots, Time Machine, cloud)
  wipe-free <volume>     Overwrite a volume's free space (leftovers of earlier deletions, old file names)
  drives                 List external drives and whether they can be wiped
  wipe-drive <diskN>     Erase a whole external drive (admin rights; asks you to type its name)
  encrypt-check          Check that your Mac, external drives and backups are encrypted
  container <action>     Encrypted containers whose key never leaves this Mac (see: shredder container)
  traces <action>        Find and reduce traces macOS keeps (see: shredder traces)
  help                   Show this help
  version                Show the version

SHRED OPTIONS
  --from-stdin           Read paths from standard input, one per line (keeps names out of shell history)
  --passes N             Overwrite passes where overwriting helps (default 1; more adds no real safety)
  --force-overwrite      Overwrite even on the internal SSD (pointless there, wears the drive)
  --no-verify            Skip the read-back check
  --declare-hdd          Treat drives of unknown type as spinning hard disks
  --allow-hardlinks      Also shred files that have other hard links
  --then-wipe-free       Afterwards, wipe the free space of the volumes involved (raises HDD levels)
  --dry-run              Show what would happen; change nothing
  --yes                  Don't ask for confirmation
  --hide-names           Don't print file names in the preview
  --verbose              Print file names in the results
  --json                 Machine-readable output

WIPE-DRIVE OPTIONS
  --passes N             Overwrite passes (default: 1 for hard disks, 2 for flash)
  --verify MODE          none, sample (default) or full read-back check
  --format KIND          Afterwards: none (default), apfs, apfs-encrypted (recommended) or exfat
  --name NAME            Name for the new volume (default: Wiped)
  --encrypted-since-first-use
                         You confirm every volume was encrypted from the drive's first use
  --confirm diskN        Confirm without a prompt (scripts); must name the drive exactly

ASSURANCE LEVELS
  CERTAIN  Recovery would require breaking AES-256, breaking Apple's hardware encryption,
           or reassembling destroyed chips.
  STRONG   Recovery would need lab-grade work, or your password plus chip-level access.
  WEAK     Leftovers may be recoverable with forensic tools. The tool says how to do better.
"""

func runMain() -> Int32 {
    var arguments = Array(CommandLine.arguments.dropFirst())
    guard let command = arguments.first else {
        Terminal.out(usage)
        return ExitCode.usage
    }
    arguments.removeFirst()
    do {
        switch command {
        case "inspect": return try InspectCommand.run(arguments)
        case "shred": return try ShredCommand.run(arguments)
        case "copies": return try CopiesCommand.run(arguments)
        case "wipe-free": return try WipeFreeCommand.run(arguments)
        case "drives": return try DrivesCommand.run(arguments)
        case "wipe-drive": return try WipeDriveCommand.run(arguments)
        case "encrypt-check": return try EncryptCheckCommand.run(arguments)
        case "container": return try ContainerCommand.run(arguments)
        case "traces": return try TracesCommand.run(arguments)
        case "run-job": return try RunJobCommand.run(arguments)
        case "help", "--help", "-h":
            Terminal.out(usage)
            return ExitCode.ok
        case "version", "--version":
            Terminal.out(version)
            return ExitCode.ok
        default:
            throw UsageError("Unknown command '\(command)'. Run 'shredder help'.")
        }
    } catch let error as UsageError {
        Terminal.err("shredder: \(error.message)")
        return ExitCode.usage
    } catch let error as ShredError {
        Terminal.err("shredder: \(error.message(showPath: true))")
        return ExitCode.problems
    } catch {
        Terminal.err("shredder: \(error.localizedDescription)")
        return ExitCode.problems
    }
}

exit(runMain())
