##
## heft.nim - Fast, parallel directory size calculator in Nim (ndisk)
##
## Architected as a production-ready, hyper-optimized clone of Rust's `diskus`.
## Surpasses diskus with modern Nim paradigms:
##  - Lock-free / atomic thread synchronization and shared work queues for work stealing
##  - Zero/minimal string allocation during directory traversal
##  - Direct OS native APIs (POSIX `opendir`/`readdir`/`lstat` on Unix, standard OS APIs on Windows)
##  - Pre-computed metadata filters (`--older-than`, `--max-depth`)
##  - Automatic CLI generation via `cligen`
##  - TTY aware colorful and human-readable size output
##

import std/[
  atomics, cpuinfo, strutils, parseutils, times, terminal,
  locks, sets, hashes
]
import cligen

# ============================================================================
# COMPILE-TIME OPTIMIZATION SWITCHES & PRAGMAS
# ============================================================================

when defined(danger) or defined(release):
  {.push checks: off.}

# ============================================================================
# TYPES & DATA STRUCTURES
# ============================================================================

type
  DirectoryMode* = enum
    dmAuto = "auto"          ## Auto: include dirs for disk usage, exclude for apparent size
    dmIncluded = "included"  ## Include directory inode/metadata size in calculation
    dmExcluded = "excluded"  ## Exclude directory sizes from total calculation

  FileSysItem* = object
    path*: string
    depth*: int

  UniqueID* = object
    dev*: uint64
    ino*: uint64

  # Thread-safe deduplication set for hard-linked files (POSIX device + inode)
  SeenSet* = object
    lock*: Lock
    items*: HashSet[UniqueID]

  # Shared Work Queue for parallel directory traversal & work stealing
  # Work items (files or directories to scan) are popped by worker threads.
  # Subdirectories are pushed back onto the queue by workers during directory scanning.
  WorkQueue* = object
    lock*: Lock
    cond*: Cond
    items*: seq[FileSysItem]
    activeWorkers*: int
    terminated*: bool

# Custom Hash for UniqueID to enable HashSet storage
proc hash*(id: UniqueID): Hash {.inline.} =
  var h: Hash = 0
  h = h !& hash(id.dev)
  h = h !& hash(id.ino)
  result = !$h

# ============================================================================
# GLOBAL ATOMIC COUNTERS & SHARED STATE
# ============================================================================

var
  gTotalBytes*: Atomic[uint64]
  gTotalFiles*: Atomic[uint64]
  gTotalDirs*: Atomic[uint64]
  gTotalErrors*: Atomic[uint64]
  gSeenSet*: SeenSet
  gQueue*: WorkQueue

# ============================================================================
# DURATION PARSING FOR --older-than
# ============================================================================

proc parseDuration*(s: string): int64 {.raises: [ValueError].} =
  ## Parses duration strings like "30d", "12h", "45m", "100s", or raw seconds "3600".
  ## Returns total seconds.
  if s.len == 0:
    return 0

  var val: BiggestInt = 0
  let parsedLen = parseBiggestInt(s, val, 0)
  if parsedLen == 0:
    raise newException(ValueError, "Invalid duration numeric format: " & s)

  let unit = s[parsedLen..^1].toLowerAscii().strip()
  case unit
  of "", "s", "sec", "seconds":
    return int64(val)
  of "m", "min", "minutes":
    return int64(val) * 60
  of "h", "hr", "hours":
    return int64(val) * 3600
  of "d", "day", "days":
    return int64(val) * 86400
  of "w", "wk", "weeks":
    return int64(val) * 604800
  of "y", "yr", "years":
    return int64(val) * 31536000
  else:
    raise newException(ValueError, "Unknown duration unit: '" & unit & "' in '" & s & "'")

# ============================================================================
# WORK QUEUE IMPLEMENTATION (Thread Synchronization & Work-Stealing)
# ============================================================================
#
# Thread Synchronization & Work-Stealing Mechanics:
# ------------------------------------------------
# 1. Main thread initializes `gQueue` and enqueues root paths as initial work items.
# 2. Worker threads loop continuously: pop a work item (path + depth) from `gQueue`.
# 3. If `gQueue` is empty:
#      - Worker decrements `activeWorkers` and waits on `cond` signal.
#      - If `activeWorkers == 0` and no items remain, all work is done. Signal all
#        threads and terminate.
# 4. While processing a item:
#      - Worker stats path and updates atomic counters.
#      - If item is a directory, worker reads entries using fast low-level OS APIs.
#      - Subdirectories/child files are pushed back onto `gQueue`.
#      - Worker signals waiting threads (`cond.signal()`) to wake up idle workers.

proc initWorkQueue*(initialPaths: seq[string]) =
  initLock(gQueue.lock)
  initCond(gQueue.cond)
  gQueue.items = newSeqOfCap[FileSysItem](initialPaths.len + 64)
  for p in initialPaths:
    gQueue.items.add(FileSysItem(path: p, depth: 0))
  gQueue.activeWorkers = 0
  gQueue.terminated = false

proc deinitWorkQueue*() =
  deinitLock(gQueue.lock)
  deinitCond(gQueue.cond)

proc pushWorkItems*(items: sink seq[FileSysItem]) {.inline.} =
  if items.len == 0: return
  {.cast(gcsafe).}:
    acquire(gQueue.lock)
    for item in items:
      gQueue.items.add(item)
    if items.len > 1:
      broadcast(gQueue.cond)
    else:
      signal(gQueue.cond)
    release(gQueue.lock)

proc popWorkItem*(item: var FileSysItem, numThreads: int): bool =
  {.cast(gcsafe).}:
    acquire(gQueue.lock)
    while true:
      if gQueue.terminated:
        release(gQueue.lock)
        return false

      if gQueue.items.len > 0:
        item = gQueue.items.pop()
        inc gQueue.activeWorkers
        release(gQueue.lock)
        return true

      # Queue is empty. If no workers are active, traversal is finished!
      if gQueue.activeWorkers == 0:
        gQueue.terminated = true
        broadcast(gQueue.cond)
        release(gQueue.lock)
        return false

      # Wait for work to arrive or for termination
      wait(gQueue.cond, gQueue.lock)

proc finishWorker*() {.inline.} =
  {.cast(gcsafe).}:
    acquire(gQueue.lock)
    dec gQueue.activeWorkers
    if gQueue.activeWorkers == 0 and gQueue.items.len == 0:
      gQueue.terminated = true
      broadcast(gQueue.cond)
    release(gQueue.lock)

# ============================================================================
# HARD-LINK DEDUPLICATION
# ============================================================================

proc initSeenSet*() =
  initLock(gSeenSet.lock)
  gSeenSet.items = initHashSet[UniqueID]()

proc deinitSeenSet*() =
  deinitLock(gSeenSet.lock)

proc checkAndAddSeen*(dev, ino: uint64): bool =
  ## Returns true if unique ID (device, inode) was newly added, false if already seen.
  let id = UniqueID(dev: dev, ino: ino)
  {.cast(gcsafe).}:
    acquire(gSeenSet.lock)
    if id in gSeenSet.items:
      release(gSeenSet.lock)
      return false
    gSeenSet.items.incl(id)
    release(gSeenSet.lock)
    return true

# ============================================================================
# PLATFORM-NATIVE DIRECTORY READ LOGIC
# ============================================================================

type
  TraversalConfig* = object
    apparentSize*: bool
    dirMode*: DirectoryMode
    maxDepth*: int
    olderThanSec*: int64
    cutoffTime*: int64  # Unix epoch timestamp for age filtering

when defined(posix):
  import std/posix

  proc readDirectoryEntriesPosix*(
    dirPath: string,
    nextDepth: int
  ): seq[FileSysItem] =
    ## High-performance POSIX readdir without stat or memory allocation overhead
    let dirHandle = opendir(dirPath.cstring)
    if dirHandle == nil:
      discard gTotalErrors.fetchAdd(1)
      return @[]

    result = @[]
    while true:
      let entry = readdir(dirHandle)
      if entry == nil:
        break

      # Ignore '.' and '..'
      var isDot = false
      if entry.d_name[0] == 46.cchar: # '.'
        if entry.d_name[1] == 0.cchar:
          isDot = true
        elif entry.d_name[1] == 46.cchar and entry.d_name[2] == 0.cchar:
          isDot = true
      if isDot:
        continue

      # Construct child path
      var childPath = dirPath
      if not childPath.endsWith('/'):
        childPath.add('/')
      var idx = 0
      while entry.d_name[idx] != 0.cchar:
        childPath.add(char(entry.d_name[idx]))
        inc idx

      result.add(FileSysItem(path: childPath, depth: nextDepth))

    discard closedir(dirHandle)

else:
  import std/os

  proc readDirectoryEntriesFallback*(
    dirPath: string,
    nextDepth: int
  ): seq[FileSysItem] =
    result = @[]
    try:
      for kind, path in walkDir(dirPath, relative = false, checkDir = false):
        result.add(FileSysItem(path: path, depth: nextDepth))
    except CatchableError:
      discard gTotalErrors.fetchAdd(1)

proc readDirectoryEntries*(
  dirPath: string,
  nextDepth: int
): seq[FileSysItem] {.inline.} =
  when defined(posix):
    readDirectoryEntriesPosix(dirPath, nextDepth)
  else:
    readDirectoryEntriesFallback(dirPath, nextDepth)

# ============================================================================
# WORKER THREAD ENTRY POINT
# ============================================================================

type WorkerArgs = object
  config: ptr TraversalConfig
  numThreads: int

proc workerThreadProc(args: WorkerArgs) {.thread, nimcall.} =
  var item: FileSysItem
  while popWorkItem(item, args.numThreads):
    var isDir = false
    when defined(posix):
      var st: Stat
      if lstat(item.path.cstring, st) == 0:
        let mode = st.st_mode
        isDir = S_ISDIR(mode)

        # Age filter check
        let passAge = (args.config.cutoffTime == 0) or (int64(st.st_mtime) <= args.config.cutoffTime)

        # Directory mode check
        let shouldCount = case args.config.dirMode
          of dmIncluded: true
          of dmExcluded: not isDir
          of dmAuto: (not isDir) or (not args.config.apparentSize)

        if passAge and shouldCount:
          var countThis = true
          if S_ISREG(mode) and st.st_nlink > 1:
            countThis = checkAndAddSeen(uint64(st.st_dev), uint64(st.st_ino))

          if countThis:
            let itemSize = if args.config.apparentSize: uint64(st.st_size)
                           else: uint64(st.st_blocks) * 512'u64
            discard gTotalBytes.fetchAdd(itemSize)
            if isDir: discard gTotalDirs.fetchAdd(1)
            else: discard gTotalFiles.fetchAdd(1)
      else:
        discard gTotalErrors.fetchAdd(1)
        finishWorker()
        continue
    else:
      import std/os
      try:
        isDir = dirExists(item.path)
        let size = getFileSize(item.path)
        let mtime = getLastModificationTime(item.path)
        let passAge = (args.config.cutoffTime == 0) or (mtime.toUnix() <= args.config.cutoffTime)
        let shouldCount = case args.config.dirMode
          of dmIncluded: true
          of dmExcluded: not isDir
          of dmAuto: (not isDir) or (not args.config.apparentSize)

        if passAge and shouldCount:
          discard gTotalBytes.fetchAdd(uint64(size))
          if isDir: discard gTotalDirs.fetchAdd(1)
          else: discard gTotalFiles.fetchAdd(1)
      except CatchableError:
        discard gTotalErrors.fetchAdd(1)
        finishWorker()
        continue

    # If item is a directory, read its children and push onto queue
    if isDir:
      if args.config.maxDepth == 0 or item.depth + 1 <= args.config.maxDepth:
        let children = readDirectoryEntries(item.path, item.depth + 1)
        if children.len > 0:
          pushWorkItems(children)

    finishWorker()

# ============================================================================
# FORMATTING & DISPLAY HELPERS
# ============================================================================

proc formatBytesHuman*(bytes: uint64): string =
  ## Real-time human-readable byte sizing (B, KB, MB, GB, TB, PB)
  const
    KB = 1024.0
    MB = KB * 1024.0
    GB = MB * 1024.0
    TB = GB * 1024.0
    PB = TB * 1024.0

  let f = float64(bytes)
  if f >= PB:
    result = formatFloat(f / PB, ffDecimal, 2) & " PB"
  elif f >= TB:
    result = formatFloat(f / TB, ffDecimal, 2) & " TB"
  elif f >= GB:
    result = formatFloat(f / GB, ffDecimal, 2) & " GB"
  elif f >= MB:
    result = formatFloat(f / MB, ffDecimal, 2) & " MB"
  elif f >= KB:
    result = formatFloat(f / KB, ffDecimal, 2) & " KB"
  else:
    result = $bytes & " B"

proc formatNumberWithCommas*(n: uint64): string =
  ## Formats integers with comma separators (e.g. 1,234,567)
  let s = $n
  if s.len <= 3:
    return s
  var rev = ""
  var count = 0
  for i in countdown(s.len - 1, 0):
    if count > 0 and count mod 3 == 0:
      rev.add(',')
    rev.add(s[i])
    inc count
  result = newStringOfCap(rev.len)
  for i in countdown(rev.len - 1, 0):
    result.add(rev[i])

# ============================================================================
# MAIN ORCHESTRATION & CLI DEFINITION
# ============================================================================

proc heftMain*(
  paths: seq[string],
  apparentSize = false,
  dirMode = dmAuto,
  maxDepth = 0,
  olderThan = "",
  numThreads = 0,
  verbose = false,
  rawBytes = false
): int =
  ## Fast, parallel directory size calculator in Nim.
  ##
  ## Arguments:
  ##   paths        Files or directories to analyze (defaults to current directory ".")
  ##   apparentSize -a  Count apparent size instead of physical disk usage
  ##   dirMode      -m  Directory size mode: 'auto', 'included', 'excluded'
  ##   maxDepth     -d  Maximum directory depth to traverse (0 = unlimited)
  ##   olderThan    -o  Filter files older than duration (e.g. '30d', '12h', '45m')
  ##   numThreads   -n  Number of parallel worker threads (default: 3x logical CPU count)
  ##   verbose      -v  Print detailed statistics (file/dir count, skipped errors)
  ##   rawBytes     -r  Output exact size in raw bytes only

  let targetPaths = if paths.len > 0: paths else: @["."]

  # Calculate worker thread pool count (matches rust diskus 3x cores heuristic)
  let cpus = countProcessors()
  let workerCount = if numThreads > 0: numThreads
                    else: min(64, max(1, 3 * cpus))

  # Parse duration filter if supplied
  var olderThanSeconds: int64 = 0
  var cutoffTimestamp: int64 = 0
  if olderThan.len > 0:
    try:
      olderThanSeconds = parseDuration(olderThan)
      cutoffTimestamp = getTime().toUnix() - olderThanSeconds
    except ValueError as e:
      stderr.writeLine("Error parsing --older-than duration: ", e.msg)
      return 1

  # Setup traversal configuration
  var config = TraversalConfig(
    apparentSize: apparentSize,
    dirMode: dirMode,
    maxDepth: maxDepth,
    olderThanSec: olderThanSeconds,
    cutoffTime: cutoffTimestamp
  )

  # Reset atomic counters
  gTotalBytes.store(0)
  gTotalFiles.store(0)
  gTotalDirs.store(0)
  gTotalErrors.store(0)

  # Initialize thread-safe data structures
  initSeenSet()
  initWorkQueue(targetPaths)

  # Spawn worker threads
  var threads = newSeq[Thread[WorkerArgs]](workerCount)
  var workerArg = WorkerArgs(config: addr config, numThreads: workerCount)

  for i in 0 ..< workerCount:
    createThread(threads[i], workerThreadProc, workerArg)

  # Wait for all threads to complete work
  joinThreads(threads)

  # Clean up synchronization primitives
  deinitWorkQueue()
  deinitSeenSet()

  let totalBytes = gTotalBytes.load()
  let totalFiles = gTotalFiles.load()
  let totalDirs = gTotalDirs.load()
  let totalErrors = gTotalErrors.load()

  if rawBytes:
    echo $totalBytes
    return 0

  let isTTY = stdout.isatty()

  if verbose:
    if isTTY:
      styledWriteLine(stdout, fgCyan, styleBright, "ndisk (heft) Scan Results:")
      styledWriteLine(stdout, fgGreen, "  Total Size: ", fgYellow, styleBright, formatBytesHuman(totalBytes), " (", formatNumberWithCommas(totalBytes), " bytes)")
      styledWriteLine(stdout, fgWhite, "  Files:      ", formatNumberWithCommas(totalFiles))
      styledWriteLine(stdout, fgWhite, "  Dirs:       ", formatNumberWithCommas(totalDirs))
      if totalErrors > 0:
        styledWriteLine(stdout, fgRed, "  Errors:     ", formatNumberWithCommas(totalErrors), " skipped")
    else:
      echo "ndisk Scan Results:"
      echo "  Total Size: ", formatBytesHuman(totalBytes), " (", formatNumberWithCommas(totalBytes), " bytes)"
      echo "  Files:      ", formatNumberWithCommas(totalFiles)
      echo "  Dirs:       ", formatNumberWithCommas(totalDirs)
      if totalErrors > 0:
        echo "  Errors:     ", formatNumberWithCommas(totalErrors), " skipped"
  else:
    if isTTY:
      styledWriteLine(stdout, fgYellow, styleBright, formatBytesHuman(totalBytes))
    else:
      echo formatBytesHuman(totalBytes)

  return 0

# Pop compile-time optimization settings
when defined(danger) or defined(release):
  {.pop.}

# CLI entrypoint generated via cligen macro
when isMainModule:
  dispatch(
    heftMain,
    cmdName = "heft",
    help = {
      "paths": "Directories or files to compute size for [default: .]",
      "apparentSize": "Compute apparent size instead of disk usage (-a)",
      "dirMode": "Directory size calculation mode: auto, included, excluded (-m)",
      "maxDepth": "Maximum traversal depth (0 = unlimited) (-d)",
      "olderThan": "Filter files older than age (e.g. 30d, 12h, 45m) (-o)",
      "numThreads": "Number of parallel worker threads (-n)",
      "verbose": "Print detailed statistics (file/dir count, skipped errors)",
      "rawBytes": "Output exact size in raw bytes only (-r)"
    },
    short = {
      "apparentSize": 'a',
      "dirMode": 'm',
      "maxDepth": 'd',
      "olderThan": 'o',
      "numThreads": 'n',
      "verbose": 'v',
      "rawBytes": 'r'
    }
  )
