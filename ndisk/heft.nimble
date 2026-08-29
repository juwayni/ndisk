# Package

version       = "0.1.0"
author        = "ndisk developers"
description   = "Fast, parallel directory size calculator in Nim"
license       = "MIT"
bin           = @["heft"]

# Dependencies

requires "nim >= 2.0.0"
requires "cligen >= 1.0.0"

# Compiler switches for hyper-optimized, tiny static binary
switch("threads", "on")
switch("mm", "orc")
switch("d", "danger")
switch("opt", "size")
switch("passC", "-flto")
switch("passL", "-flto -s")
switch("panics", "on")
