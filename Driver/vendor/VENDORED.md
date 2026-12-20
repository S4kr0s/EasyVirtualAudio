# Vendored dependencies

## libASPL

- Source: https://github.com/gavv/libASPL
- Version: v3.1.2 (commit 47f688ed6bb637ab8b7f4b36864734b2b1f69b6b, 2025-04-14)
- License: MIT (see libASPL/LICENSE; parts derived from Apple sample code, see LICENSE.apple*)
- Removed: test/, doc/, examples/, Doxyfile, Main.dox, .github/, scripts/, src/*.json, CMakeLists.txt, Makefile, libASPLConfig.cmake.in, README.md, CHANGES.md, .clang-format, .gitignore
- Local patches: none. Built by the top-level Makefile with clang++ (no CMake); the generated
  src/*.g.cpp files are part of the upstream tree.
