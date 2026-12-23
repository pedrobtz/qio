## Submission

This is a minor release, 54 days after 0.1.2. It adds reading of nested
columns (structs, lists and maps), which a dependent package needs in order
to read the nested columns of Delta Lake checkpoint files from a released
version of qio. It also fixes wrong values when reading 64-bit
delta-encoded integers whose deltas need 33 to 63 bits, and two defects in
the bundled 'carquet' library: corrupt levels that were read as valid data,
and pointer arithmetic that clang's UBSan reports. See NEWS.md.

## R CMD check results

0 errors | 0 warnings | 0 notes

On every environment below: R CMD check `--as-cran` locally on macOS
(R 4.6.2), and on GitHub Actions for the release commit.

## Test environments

* Local macOS, R release
* GitHub Actions R CMD check `--as-cran`: macOS (release), Windows
  (release, R-devel), Ubuntu (release, oldrel-1), and the CRAN-like
  clang23, ubuntu-clang and ubuntu-gcc16 containers (R-devel), plus CRAN's
  NOSUGGESTS setup
* GitHub Actions native checks: clang and gcc UBSan, clang-ASAN and
  gcc-ASAN, Valgrind, rchk, LTO, gctorture, and the rcnst, rlibro and vnu
  checks

## Reverse dependencies

There are currently no reverse dependencies on CRAN.
