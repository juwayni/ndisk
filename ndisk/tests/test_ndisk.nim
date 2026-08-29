##
## test_ndisk.nim - Unit & Integration tests for ndisk (heft)
##

import std/[unittest, os, strutils, times, osproc, atomics]
import ../heft

suite "ndisk Unit & Integration Tests":

  setup:
    let testDir = getTempDir() / "ndisk_test_env"
    removeDir(testDir)
    createDir(testDir)
    createDir(testDir / "subdirA")
    createDir(testDir / "subdirB" / "nested")

    # Create dummy files with known sizes
    writeFile(testDir / "file1.txt", "Hello World!\n") # 13 bytes
    writeFile(testDir / "subdirA" / "file2.txt", "1234567890") # 10 bytes
    writeFile(testDir / "subdirB" / "nested" / "file3.txt", "Deep file content") # 17 bytes

  teardown:
    removeDir(getTempDir() / "ndisk_test_env")

  test "Duration parsing":
    check parseDuration("10s") == 10
    check parseDuration("5m") == 300
    check parseDuration("2h") == 7200
    check parseDuration("1d") == 86400
    check parseDuration("2w") == 1209600
    expect(ValueError):
      discard parseDuration("invalid_val")

  test "Byte formatting":
    check formatBytesHuman(500) == "500 B"
    check formatBytesHuman(2048) == "2.00 KB"
    check formatBytesHuman(1048576 * 5) == "5.00 MB"

  test "Number formatting":
    check formatNumberWithCommas(100) == "100"
    check formatNumberWithCommas(1234) == "1,234"
    check formatNumberWithCommas(1234567) == "1,234,567"

  test "Apparent size traversal":
    let total = heftMain(paths = @[testDir], apparentSize = true, dirMode = dmIncluded, rawBytes = true)
    check total == 0
    # Expected apparent size: 13 + 10 + 17 = 40 bytes plus 3 files + 4 dirs
    check gTotalBytes.load() >= 40'u64
    check gTotalFiles.load() == 3'u64
    check gTotalDirs.load() == 4'u64

  test "Depth limiting":
    # Max depth = 1 should not traverse into subdirB/nested
    let total = heftMain(paths = @[testDir], apparentSize = true, dirMode = dmIncluded, maxDepth = 1, rawBytes = true)
    check total == 0
    # Depth 0: testDir (dir)
    # Depth 1: file1.txt (file), subdirA (dir), subdirB (dir)
    # Depth 2: subdirA/file2.txt, subdirB/nested (excluded by maxDepth = 1)
    check gTotalFiles.load() == 1'u64
    check gTotalDirs.load() == 3'u64

  test "Older than age filter":
    # Set modification time of file1.txt to 2 days ago
    let twoDaysAgo = getTime() - initDuration(days = 2)
    setLastModificationTime(testDir / "file1.txt", twoDaysAgo)

    # Filter --older-than 1d (older than 1 day)
    let total = heftMain(paths = @[testDir], apparentSize = true, olderThan = "1d", rawBytes = true)
    check total == 0
    # Only file1.txt is older than 1 day
    check gTotalFiles.load() == 1'u64

  test "Binary CLI invocation":
    let binPath = currentSourcePath().parentDir() / "heft_test_bin"
    let srcPath = currentSourcePath().parentDir().parentDir() / "heft.nim"
    # Build a temp binary to test CLI
    let compileCmd = "nim c --hints:off --warnings:off -o:" & binPath & " " & srcPath
    check execCmd(compileCmd) == 0

    let (output, exitCode) = execCmdEx(binPath & " -r -a " & testDir)
    check exitCode == 0
    check output.strip().parseUInt() >= 40
    removeFile(binPath)
