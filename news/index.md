# Changelog

## qio 0.2.0

### Breaking changes

Nested reading (below) changes what some existing calls return
([\#87](https://github.com/pedrobtz/qio/issues/87)):

- Files whose nested columns used to be dropped with a message now
  return them, so their results gain columns.
- `columns = "s.a"`, a leaf inside a struct, used to give a message and
  no column; it now returns a column named `s` holding only that field.
- Naming in `columns` a nested leaf or group that qio cannot read, such
  as a list of structs, used to give a message; it is now an error of
  class `qio_error_nested_unsupported`.
- The message for skipped nested columns has new text and the class
  `qio_message_nested_skipped`, so code matching the old text no longer
  matches it.
- [`read_plan()`](https://pedrobtz.github.io/qio/reference/read_plan.md)
  has a new `shape` column before `collectible`, so code that indexes
  the plan by position shifts.
- [`schema()`](https://pedrobtz.github.io/qio/reference/schema.md)
  carries the file’s group structure as a `qio_nodes` attribute, so
  [`identical()`](https://rdrr.io/r/base/identical.html) against a
  stored schema data frame fails.

### New features

- [`read_parquet()`](https://pedrobtz.github.io/qio/reference/read_parquet.md)
  and [`collect()`](https://pedrobtz.github.io/qio/reference/collect.md)
  read nested columns
  ([\#73](https://github.com/pedrobtz/qio/issues/73)). A struct is a
  data-frame column, a `LIST` a list-column of vectors and a `MAP` a
  list-column of key/value data frames, keeping a null struct, a null
  list, an empty list and a null element apart. `columns` takes group
  paths (`"add"`) as well as leaf paths (`"add.path"`, which returns
  `add` with only that field). Lists of structs and other shapes with a
  repetition level above 1 are left out with one message, and legacy
  lists and maps, bare repeated fields and `VARIANT` groups are refused
  the same way, never flattened.
  [`walk_batches()`](https://pedrobtz.github.io/qio/reference/walk_batches.md)
  still reads flat columns only.
  [`read_plan()`](https://pedrobtz.github.io/qio/reference/read_plan.md)
  reports each leaf’s `shape`.
- The new
  [`is_null_struct()`](https://pedrobtz.github.io/qio/reference/is_null_struct.md)
  returns an optional struct’s null rows. The mask follows the rows
  through base `[`, row assignment and vctrs, so
  [`dplyr::arrange()`](https://dplyr.tidyverse.org/reference/arrange.html),
  [`dplyr::filter()`](https://dplyr.tidyverse.org/reference/filter.html),
  [`dplyr::bind_rows()`](https://dplyr.tidyverse.org/reference/bind_rows.html),
  joins,
  [`vctrs::vec_slice()`](https://vctrs.r-lib.org/reference/vec_slice.html)
  and tibble `[` keep it right
  ([\#83](https://github.com/pedrobtz/qio/issues/83)).
- Selection and nested-read errors have condition classes inheriting
  from `qio_error`: `qio_error_unknown_column`,
  `qio_error_ambiguous_column`, `qio_error_nested_unsupported`,
  `qio_error_nested_path`, `qio_error_stale_null_mask` and
  `qio_error_internal`; see
  [`?collect`](https://pedrobtz.github.io/qio/reference/collect.md)
  ([\#99](https://github.com/pedrobtz/qio/issues/99)).
- The message
  [`read_parquet()`](https://pedrobtz.github.io/qio/reference/read_parquet.md),
  [`collect()`](https://pedrobtz.github.io/qio/reference/collect.md) and
  [`walk_batches()`](https://pedrobtz.github.io/qio/reference/walk_batches.md)
  emit when they read `DECIMAL` columns as `double` is now a condition
  of class `qio_message_decimal_double`. It names the columns with their
  precision and scale, and its `columns` field is a data frame of
  `path`, `physical_type`, `precision` and `scale`, so a caller can
  muffle it with
  [`withCallingHandlers()`](https://rdrr.io/r/base/conditions.html) for
  the columns it has checked
  ([\#74](https://github.com/pedrobtz/qio/issues/74)).

### Bug fixes

- `INT64` columns encoded as `DELTA_BINARY_PACKED` read correctly
  whatever the bit width of their deltas. A width from 33 to 63 other
  than 40, 48 or 56 returned wrong values or failed with an “encodings …
  not supported” error; such widths are common in unsorted timestamps
  written by Spark and DuckDB
  ([\#84](https://github.com/pedrobtz/qio/issues/84), vendored carquet
  fix).
- Columns that share a path, as Arrow writes two columns of one name,
  each get their own conversion; the second used to get the first one’s,
  turning an `INT32` into a `Date`
  ([\#44](https://github.com/pedrobtz/qio/issues/44)).
- A definition or repetition level above its column’s maximum is an
  error even when it fits the level’s bit width; such a corrupt file
  used to read as valid data whenever the maximum was one less than a
  power of two ([\#88](https://github.com/pedrobtz/qio/issues/88),
  vendored carquet fix).
- A data page with no values, which Arrow writes between two pages of a
  repeated column, no longer stops a read (vendored carquet fix).
- Reading a nullable string column with compressed pages no longer does
  undefined pointer arithmetic that clang’s UBSan reports
  ([\#91](https://github.com/pedrobtz/qio/issues/91), vendored carquet
  fix).

### Other changes

- The decimal message and the documentation no longer promise exact
  decimals, or other features, for a named release
  ([\#86](https://github.com/pedrobtz/qio/issues/86)).

## qio 0.1.2

CRAN release: 2026-11-14

### New features

- [`write_parquet()`](https://pedrobtz.github.io/qio/reference/write_parquet.md)
  writes a list of raw vectors as a binary (`BYTE_ARRAY`) column, with
  `NULL` for a missing value, and
  [`parquet_schema()`](https://pedrobtz.github.io/qio/reference/parquet_schema.md)
  declares it as `"BINARY"`, `"GEOMETRY"` or `"GEOGRAPHY"`. The
  geospatial types hold well-known binary (WKB) with a `crs`, stored as
  given, and for `GEOGRAPHY` an edge `algorithm`.
- qio records each geospatial column chunk’s statistics as the Parquet
  specification defines them. The geometry types are the top-level ones
  only: a MultiPolygon is listed, its polygons are not. `GEOMETRY`
  chunks get a bounding box, and a `NaN` coordinate is left out of its
  own dimension only. `GEOGRAPHY` chunks get no bounding box, because a
  geodesic edge can leave the box of its vertices. A chunk holding a
  value that is not valid WKB records no geospatial statistics, so
  readers cannot skip it by mistake.
- [`geospatial_statistics()`](https://pedrobtz.github.io/qio/reference/geospatial_statistics.md)
  reports the bounding box and geometry types of every `GEOMETRY` and
  `GEOGRAPHY` column chunk, from qio’s files or any other writer’s, so
  readers can choose row groups by box before reading data.

### Bug fixes

- Fixed `write_parquet(append = TRUE)` leaving the original file
  unreadable when the append failed with an error after writing its
  first new row group
  ([\#34](https://github.com/pedrobtz/qio/issues/34)). An error during
  an append now leaves the file as it was, and `"bytes"`-encoded strings
  in columns, names, metadata or `crs` are refused before any file is
  touched.
- [`bloom_filter_may_contain()`](https://pedrobtz.github.io/qio/reference/bloom_filter_may_contain.md)
  no longer reports `FALSE`, “definitely absent”, for values that are
  present.
  [`bit64::integer64`](https://bit64.r-lib.org/reference/bit64-package.html)
  values are hashed exactly, and unsigned columns are checked by their
  stored bit pattern. A fraction, an out-of-range value, or a classed
  value such as a factor or `POSIXct` is now an error instead of a
  `FALSE`, so code that relied on that `FALSE` must convert its values
  first ([\#43](https://github.com/pedrobtz/qio/issues/43)).
- An explicit `INT32` column no longer writes -2147483648 as a missing
  value. That value is R’s integer `NA`, so it is now refused like any
  other out-of-range value, and the error names the row and the value
  ([\#38](https://github.com/pedrobtz/qio/issues/38)).
- [`schema()`](https://pedrobtz.github.io/qio/reference/schema.md)
  reports a `GEOMETRY` or `GEOGRAPHY` CRS whole however long it is.
  Files that put inline PROJJSON there, as DuckDB does, had it cut to
  127 bytes.

## qio 0.1.1

CRAN release: 2026-09-29

- Fixed undefined behavior reported by CRAN’s sanitizer checks (M1-SAN,
  clang-UBSAN and gcc-UBSAN). Batch reads no longer load integer and
  floating-point values through misaligned pointers, and writing a
  string column that contains empty strings no longer passes a NULL
  pointer to `memcmp()` or `memcpy()`. Results were already correct;
  only the undefined behavior is removed.

## qio 0.1.0

CRAN release: 2026-09-28

- Initial release.
