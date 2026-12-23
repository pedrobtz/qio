# Parquet-to-R type contracts

This file owns qio's current and target type behavior. Package scope belongs in
[`roadmap.md`](roadmap.md); physical decoding constraints belong in
[`carquet.md`](carquet.md).

Parquet physical types describe storage (`INT64`, `BYTE_ARRAY`); logical types
describe meaning (`TIMESTAMP`, `STRING`). Logical types therefore take
precedence over physical fallbacks.

## Rules

1. `read_parquet()`, `collect()`, and `walk_batches()` use the same read plan.
2. Physical decoding stays in C; logical conversion and R classes stay in the
   shared R plan unless fidelity requires a different C output mode.
3. Exact data is never silently converted to a lossy or textual form.
4. Returned R values own their memory; they never borrow a carquet batch.
5. Unsupported mappings fail with the column path and relevant type details.
6. Ordinary R types get unambiguous defaults. Ambiguous writes require
   `parquet_schema()`.
7. Read and write mappings are symmetric when one R type identifies one
   Parquet type.
8. `qio_type_registry()` is authoritative for physical fallbacks;
   `parquet_type_mapping()` must be generated from it.

The user-facing consolidation of everything below is `?qio-types`, generated
from `R/types.R`: one table of physical type, logical annotation, resulting R
type, precision notes, and write support. This file remains the owner of the
contracts and the reasoning; that topic is the reference a user reads. Change
this file first, then keep the table in step.

## Current behavior

Nulls become the corresponding R `NA`. Materializing reads accept `int64`,
`time`, and `tz`; see [64-bit integers](#64-bit-integers) and
[Timestamps and time of day](#timestamps-and-time-of-day). Unsigned columns are
never returned as negative values, at any width.

### Reads

| Parquet storage | Current R result | Limitation |
|---|---|---|
| `BOOLEAN` | logical | — |
| `INT32` | integer or `Date` | Only `DATE` is interpreted; stored `-2147483648` becomes `NA` with a warning (see [INT32 sentinel values](#int32-sentinel-values)) |
| `INT64` | numeric, `bit64::integer64`, or `POSIXct` | Selected by `int64`; unrepresentable values become `NA` with one warning per affected column |
| `INT96` | UTC `POSIXct` | Read-only legacy timestamp |
| `FLOAT`, `DOUBLE` | numeric | `FLOAT` is widened to double |
| `BYTE_ARRAY` | character or list of raw | Character only with a `STRING`, `ENUM`, or `JSON` annotation; validated as UTF-8 |
| `FIXED_LEN_BYTE_ARRAY` | list of raw, character, or numeric | Raw by default; `UUID` becomes canonical text and `FLOAT16` widens to double |

`read_parquet()` and `collect()` materialize flat leaves and, since 0.2.0,
structs, `MAP` and `LIST` of repetition level 1; see
[Nested values](#nested-values). Deeper shapes are omitted with one
operation-level message. `walk_batches()` materializes flat leaves only. If
nothing is selected, the result has zero columns and preserves its row count.

`DATE` and UTC-adjusted `TIMESTAMP` conversions are applied by the shared R read
plan. Other logical annotations are visible through `schema()` but currently
use their physical fallback when one exists.

Bytes are only text when the file says so. An unannotated `BYTE_ARRAY` is
arbitrary bytes and reads as a list of raw vectors, where a null value is a
`NULL` element. Text columns are validated as UTF-8 and fail with the column
path and row when they are not.

### Writes

| R input | Inferred Parquet output | Notes |
|---|---|---|
| logical | `BOOLEAN` | Optional when any value is `NA` |
| integer | `INT32` | Optional when any value is `NA` |
| numeric | `DOUBLE` | `NA` is null; `NaN` is a value |
| character, factor | `BYTE_ARRAY` + `STRING` | Factors lose their levels |
| `Date` | `INT32` + `DATE` | Days since 1970-01-01 |
| `POSIXct` | `INT64` + UTC `TIMESTAMP` | Microseconds by default |
| list of raw vectors | `BYTE_ARRAY` | `NULL` is null; since 0.1.2 |

`parquet_schema()` supplies reusable partial overrides. Explicit schemas
currently support `BOOLEAN`, `INT32`, `INT64`, `FLOAT`, `DOUBLE`, `STRING`,
`DATE`, UTC `TIMESTAMP` in millisecond, microsecond, or nanosecond units, and,
since 0.1.2, `BINARY`, `GEOMETRY`, and `GEOGRAPHY` over a list of raw vectors.

`GEOMETRY` and `GEOGRAPHY` take WKB, which qio stores without parsing.
`crs` defaults to `OGC:CRS84` and holds at most 127 bytes, the size carquet
gives it; a longer CRS such as PROJJSON goes in the footer metadata, with
`crs = "projjson:<key>"` naming the key, as the Parquet specification
provides. `GEOGRAPHY` takes `algorithm` (`SPHERICAL` by default, `VINCENTY`,
`THOMAS`, `ANDOYER`, `KARNEY`). carquet records each column chunk's
GeospatialStatistics (bounding box and ISO WKB geometry types) from the WKB,
and `geospatial_statistics()` reads them back from any writer's file. The
schema details string is the one `schema()` reports when reading back:
`crs=<crs>`, and `crs=<crs>, algorithm=<algorithm>` for `GEOGRAPHY`. A file's
CRS is reported whole whatever its length; only writing is held to 127 bytes.
Explicit `INT64` input must be finite, whole, and within `[-2^53, 2^53]`.

Double-backed 64-bit integer objects currently infer `DOUBLE`.

## Target mappings

### Numeric and temporal

| Parquet type | R result | Contract |
|---|---|---|
| `BOOLEAN` | logical | Existing mapping |
| signed `INTEGER(8/16/32)` | integer | Validate annotation against storage |
| signed `INTEGER(64)` or bare `INT64` | numeric or `bit64::integer64` | Selected by `int64`; see below |
| unsigned `INTEGER(8/16)` | integer | Exact |
| unsigned `INTEGER(32)` | numeric | Exact |
| unsigned `INTEGER(64)` | numeric or `bit64::integer64` | Selected by `int64`; see below |
| `FLOAT`, `DOUBLE`, `FLOAT16` | numeric | Widen smaller IEEE formats to double |
| `NULL` | all-`NA` logical | Preserve row count |
| `DATE` | `Date` | Days since Unix epoch |
| UTC `TIMESTAMP` | `POSIXct` | Instant displayed in `tz` |
| non-UTC `TIMESTAMP` | `POSIXct` | Wall clock interpreted in `tz` |
| `TIME` | numeric or `hms` | Seconds since midnight, selected by `time` |
| `INTERVAL` | list-column of 12-byte raw vectors | Exact bytes; a dedicated class is not yet supported |

Ordinary numeric input continues to infer `DOUBLE`. `FLOAT`, `FLOAT16`, and
`INT64` writes require an explicit schema.

R's `integer` reserves `INT_MIN` as `NA_INTEGER`, so no R integer vector can
carry a stored INT32 `-2147483648`. See
[INT32 sentinel values](#int32-sentinel-values) for the contract.

`POSIXct` is double seconds. Microsecond and nanosecond values may lose
subsecond precision far from the epoch; conversions must check overflow and
define rounding. New `INT96` output will not be added.

### Text, binary, and exact values

| Parquet type | R result |
|---|---|
| `STRING`, `ENUM`, `JSON` | character |
| unannotated `BYTE_ARRAY`, `BSON` | list-column of raw vectors |
| `FIXED_LEN_BYTE_ARRAY` | list-column of fixed-length raw vectors |
| `UUID` | canonical character UUID |
| `DECIMAL` | `double`; exact fixed-point character is not yet supported |

Ordinary character input continues to infer `STRING`. Writes of fixed
binary, `UUID`, `FLOAT16`, `ENUM`, `BSON`, and decimal are not yet supported
(binary arrived in 0.1.2, as a list of raw vectors);
`write_parquet()` rejects those R inputs with a clear error today. When they
land they will require explicit schemas, since none of these is identified
unambiguously by an ordinary R type.

Extension types are not yet interpreted, and qio has no code for them. What
falls out of the rules above is the whole of their behavior:

- `GEOMETRY` and `GEOGRAPHY` are single `BYTE_ARRAY` leaves, so their WKB bytes
  read as raw list-columns. `schema()` continues to report `crs` and the edge
  algorithm; no other metadata is attached to the column. Since 0.1.2 qio also
  writes them and reports their GeospatialStatistics; turning the WKB into
  geometries is a downstream package's job (zugeo's GeoParquet support is
  built on these).
- `VARIANT` is a group, so it is skipped with the other nested columns.
- `INTERVAL` is a fixed 12-byte leaf, so it reads as a fixed-length raw vector.

Richer interpretation belongs in a later release or in downstream packages.
Reading these as exact bytes now means a later structured mapping changes a
column's class, which [Compatibility](#compatibility) governs.

### Nested values

| Parquet structure | R result |
|---|---|
| group/struct | nested data-frame column; an optional one is `c("qio_struct", "data.frame")` with a null mask |
| `LIST` of a plain element | list-column of vectors |
| `MAP` of a plain key and value | list-column of key/value data frames |
| list of structs, list of lists or maps, map with group keys or values, legacy two-level list, bare repeated field, `VARIANT` | not read: skipped when implied, an error when named |

Maps are not named lists: keys need not be strings or unique. Reconstruction
distinguishes null and empty lists, null elements, and null structs;
coordinates all leaves of a top-level column; and reads from the levels
carquet returns, never from `carquet_count_rows()` or
`carquet_list_offsets()` (see [`carquet.md`](carquet.md#nested-streams)).

Decisions for 0.2.0 (#73), taken 2026-11-26 on the advice of a design review
agent, each with its reason:

1. **A null struct is a data frame with a null mask.** An optional struct is
   a `c("qio_struct", "data.frame")` column whose logical attribute `null` has
   one value per row; a required struct is a plain data frame.
   `[.qio_struct` re-subsets the mask, so outer `d[i, ]`, `head()`,
   `subset()` and column selection keep it, and decision 10 carries it
   through row assignment and vctrs; the exported accessor `is_null_struct()`
   returns all `FALSE` for any other data frame and errors when the mask no
   longer matches `nrow()`, never guessing.
   At a null row every field is `NA`, every child list and map `NULL`, and a
   child struct an all-`NA` row whose own mask is `TRUE` if it is optional.
   Reason: `chk$add$path` stays a vector, and Spark-written Delta checkpoints
   declare every field optional, so the fields alone cannot show nullness.
   Rejected: all-`NA` fields (loses the distinction), a bare attribute (lost
   on outer subsetting), and optional structs as list-columns of one-row data
   frames (slow, and breaks `chk$add$path`).
2. **Projection prunes, never flattens.** A leaf path such as `"add.path"`
   returns the top-level `add` holding a one-field struct, mask intact; a group
   path selects every leaf under it; `c("add", "add.path")` is the union. A
   `LIST` or `MAP` is selected whole by its group path; a path inside one is an
   error naming the group path to use. Top-level columns come in order of
   first mention, fields in schema order. A selector matching both a flat leaf
   literally named `a.b` and a group or leaf path `a.b` is ambiguous, as
   before. Reason: the shape of a column must not depend on how it was
   selected, and a partial map or list has no meaning.
3. **Unsupported shapes: skipped when implied, an error when named.** Reading
   all columns, or selecting an ancestor, leaves them out with one message of
   class `qio_message_nested_skipped`, whose `columns` field is a data frame
   of the leaves left out (`path`, `group`, `reason`); the text names the first
   five groups, then a count. A selector at or inside one is an error with the
   path and shape (Rule 5). `read_plan()` gives them `collectible = FALSE`,
   `shape = NA` and a note naming the group and the shape. Reason: a Delta
   checkpoint's `add.stats_parsed` can hold any user shape, and the checkpoint
   must still read.
4. **`walk_batches()` stays flat**, with the same message class and the text
   "Skipping <n> nested Parquet column(s): walk_batches() reads flat columns
   only; use collect()." Reason: a batch boundary inside a list would need
   row-aware batching that #73 does not ask for.
5. **Elements, keys, values and fields use the flat converters** and the
   `int64`, `time` and `tz` options; a null element is `NA`, a list of binary
   is a list of lists of raw with `NULL` for a null value, a map's columns are
   always `key` and `value` (writers differ on the schema's names), an empty
   list is a zero-length typed vector, an empty map a zero-row typed data
   frame, and a null list or map `NULL`. Coercion warnings name the complete
   leaf path (`add.size`), once per leaf.
6. **Recognition is structural.** A `LIST` is an annotated group with one
   repeated child group holding one leaf (not a repeated group named `array`
   or `<list>_tuple`, which the backward-compatibility rules make the
   element); a `MAP` an annotated group with one repeated child group holding
   two leaves. The names `list`, `element`, `key_value`, `key` and `value` are
   never required, so Impala's legacy `map` group reads too.
7. **`read_plan()` stays one row per leaf** and gains `shape` (`flat`,
   `struct`, `list`, `map`, or `NA`). `schema()` attaches the schema tree to a
   nested file's data frame as the attribute `qio_nodes`, which
   `read_plan()` needs; a schema data frame without it keeps nested leaves
   not collectible. The tree is used only while the schema's rows are its
   leaves in file order (same paths and names, and column index when
   present); a reordered or subset schema keeps the attribute through
   `[.data.frame` but is read as having no tree, because the tree places
   leaves by position (#90).
8. **Assembly is in R, decoding in C.** `qio_parquet_read_leaf()` returns one
   leaf's present values with its definition and repetition levels, decoded
   by the flat scatter; R assembles rows from repetition-level-0 boundaries.
   Reason: Rule 2, and no new native allocation pattern beyond one vector per
   leaf. Revisit with a benchmark if large checkpoints make it slow.
9. **Selection and nested-read errors are classed** (#99), each
   `c("<class>", "qio_error", "error", "condition")`, raised by the internal
   `qio_abort()` with no new dependency: `qio_error_unknown_column` (a path
   naming no leaf or group), `qio_error_ambiguous_column` (a path naming more
   than one), `qio_error_nested_unsupported` (a path at or inside a shape qio
   does not read), `qio_error_nested_path` (a path inside a `LIST` or `MAP`,
   or a group holding no columns), `qio_error_stale_null_mask` (a struct's
   null mask no longer matching its rows) and `qio_error_internal` (a
   consistency check). Argument checks such as `is_null_struct(1:3)` stay
   plain errors like the rest of the package's. Reason: a caller must be able
   to tell a bad selection from an unsupported shape, and tests assert the
   class, with the wording in one snapshot per class.
10. **The null mask follows every row operation or the operation refuses**
    (#83), taken 2026-12-23. `[<-.qio_struct` assigns whole rows from a data
    frame with that data frame's mask (a plain data frame's rows are not
    null) and leaves the mask alone when only fields or cells change, as
    `$<-` does; an assignment that adds rows the mask cannot describe is a
    `qio_error_stale_null_mask` error. Base `rbind()` therefore carries the
    mask of a struct of plain fields, lists and maps, and refuses a struct
    holding a struct, whose rows base R extends without the assignment
    method. For vctrs (and dplyr, tibble and tidyr through it) qio registers
    `vec_proxy()`, `vec_restore()`, `vec_ptype2()` and `vec_cast()` methods
    lazily, through `qio_s3_register()` in `.onLoad()`, so vctrs is only a
    suggestion: the proxy is the fields plus the mask as one more column,
    `.qio_null`, so slicing (`arrange()`, `filter()`, `slice()`, joins,
    tibble `[`) and combining (`vec_rbind()`, `bind_rows()`, `vec_c()`,
    `list_unchop()`) move the mask with the rows. Combining is made to work
    rather than refused, because it can be done exactly and zulake binds
    checkpoint parts. A struct combines with a struct, or with a plain data
    frame (a required struct) into a struct whose plain rows are not null; a
    row vctrs fills as missing, such as a join's unmatched key, has no struct
    and is null. Because vctrs restores a combined data frame column by
    column against its prototype and requires both to have the same columns,
    a struct's vctrs prototype (`vctrs::vec_ptype()`) carries the `.qio_null`
    column too, and so does the result of combining only zero-row inputs;
    every result with rows has the struct's own fields only. A real field
    named `.qio_null` would be taken for the mask. Rejected: refusing in
    `vec_ptype2()` (single-input `vec_rbind()` and `bind_rows()` do not call
    it, and hit a vctrs internal error), and a two-column proxy of fields and
    mask (the same internal error on every combination).

## Conversion contracts

These decisions are settled even where implementation remains open.

### INT32 sentinel values

R's `integer` reserves `INT_MIN` (`-2147483648`) as `NA_INTEGER`, so a stored
INT32 of that value cannot be represented. qio keeps the `integer` mapping and
reports the substitution rather than changing the column's type.

- A stored `-2147483648` becomes `NA_integer_`.
- Emit at most one warning per affected column, not per value, row group, or
  batch, and none at all for a column that lost nothing:
  `Some INT32 values in column '<name>' were coerced to NA because R's integer
  type reserves -2147483648 as its missing value.`
  The flag is per column and is set rather than counted, so a column that
  coerces a million values across twenty batches still warns once. Naming the
  column is the point: on a wide file an unattributed warning says data was
  lost without saying where.
- The rule applies wherever an INT32 leaf reaches R as `integer`, including
  through the `DATE` converter, and to any future signed `INTEGER(8/16/32)`
  annotation that resolves to R `integer`.

Promoting the column to `double` was rejected. `read_plan()` is a pure function
of the schema, so a data-dependent type would break the guarantee that all
three materializing reads agree, and would let `walk_batches()` yield different
types for different batches of one column.

qio's writer cannot produce a bare INT32 sentinel from an R `integer` vector,
but it can through an explicit `DATE` column, whose validated range includes
`INT_MIN`. That round trip is the reproducible in-package case; third-party
fixtures still cover bare INT32.

### 64-bit integers

Materializing reads will accept `int64 = c("double", "integer64")`; the default
is `"double"`.

| Input | `double` mode | `integer64` mode |
|---|---|---|
| signed `INT64` | Exact in `[-2^53, 2^53]`; otherwise `NA_real_` | Preserve bits as `bit64::integer64`; `-2^63` becomes its reserved `NA` sentinel |
| unsigned `INTEGER(64)` | Exact in `[0, 2^53]`; otherwise `NA_real_` | Exact through `2^63 - 1`; larger values become `NA_integer64_` |

Requirements:

- Detect limits from the original 64-bit payload, before conversion.
- Never expose the upper unsigned half as negative signed values.
- `"integer64"` requires `bit64`; fail clearly if it is unavailable.
- Track replacements per column, signed and unsigned alike. Emit at most one
  relevant warning per affected column, not per value, row group, or batch.
- In double mode, warn:
  `Some INT64 or UINT64 values in column '<name>' were coerced to NA because
  they cannot be represented exactly as R doubles; use int64 = "integer64" to
  preserve the supported 64-bit range.`
- In integer64 mode, warn:
  `Some INT64 or UINT64 values in column '<name>' were coerced to NA because
  they cannot be represented by bit64::integer64.`
- `read_plan()` records the mode, and every materializing read applies it. The
  argument surface is settled in
  [`roadmap.md`](roadmap.md#read-options): per-call arguments on
  `read_parquet()`, `collect()`, `walk_batches()`, and `read_plan()`, validated
  by one shared constructor before any allocation.

### Timestamps and time of day

Reads and writes will accept `tz = "UTC"`; validate it before allocating output
or creating a file.

- A UTC-adjusted `TIMESTAMP` is an instant. `tz` changes its display, not its
  value.
- A non-UTC `TIMESTAMP` is a wall clock. Read it in `tz`; write it by rendering
  the input in `tz`, then discard the zone. Never use the machine's local zone
  implicitly.
- A civil time that is **ambiguous** at a DST boundary -- one that occurs twice
  -- resolves to whichever instant the platform's `mktime` chooses.
- A civil time that is **nonexistent** -- inside a spring-forward gap -- has no
  instant in `tz`, and **what it becomes is platform-dependent**: BSD and macOS
  return -1 from `mktime`, which surfaces as `NA`, while glibc normalizes it to
  a valid instant. qio does not currently impose a single answer, so the same
  file can read differently on Linux and macOS. Making this deterministic is
  open; see [`read-performance.md`](read-performance.md).
- What *is* guaranteed on every platform is that such a value **affects only
  itself**. An earlier implementation re-anchored through formatted text, where
  one of them made `as.POSIXct.character` fall back to a date-only format and
  silently dropped the time of day from every value in the column.
- A non-UTC write with `tz != "UTC"` emits one operation-level message:
  `Converting POSIXct values to local time in "<tz>" before writing a non-UTC
  Parquet TIMESTAMP; the timezone is not stored in the file.`
- Do not emit that message for UTC-adjusted timestamps or `tz = "UTC"`.
- Plans and schemas report the unit, timezone, and UTC-adjusted flag.

Materializing reads will accept `time = c("numeric", "hms")`; the default is
`"numeric"`.

- Both modes contain double seconds since midnight; neither returns `POSIXct`.
- `"hms"` requires the suggested `hms` package and fails clearly when absent.
- Rescale milliseconds, microseconds, or nanoseconds to seconds while retaining
  the original unit and UTC-adjusted annotation in the plan or metadata.
- Reject non-null values outside the valid time-of-day range.

### Text and binary

- Only text annotations become character. Arbitrary bytes become raw vectors.
- Text remains character across dictionary, `PLAIN`, and mixed encoding.
  Dictionary order and row-group differences never affect the result.
- qio may use dictionary indexes internally, but it must copy strings into
  R-owned memory before the carquet reader advances.
- `FIXED_LEN_BYTE_ARRAY` validates every value against `type_length`.
- UUID input and output use canonical text and exactly 16 physical bytes.

### Decimal

qio reads decimals as `double`; exact fixed-point character is not yet
supported.

- Read every physical representation (`INT32`, `INT64`, `BYTE_ARRAY`,
  `FIXED_LEN_BYTE_ARRAY`) and apply the declared scale, so unscaled `1230` with
  scale 2 reads as `12.30`. Byte-array storage is a big-endian two's-complement
  integer.
- Emit one message per read (per `read_parquet()`, `collect()` or
  `walk_batches()` call, never per column or batch) saying how many decimal
  columns were read as `double`, naming them with their precision and scale
  (the first five, then a count), and that the values may be inexact. A
  `double` holds a decimal exactly only when the unscaled integer is within
  `[-2^53, 2^53]`; larger precisions lose low-order digits.
- The message is a condition of class
  `c("qio_message_decimal_double", "message", "condition")`, built with base
  `structure()` like any other R condition. Its `columns` field is a data
  frame with one row per selected decimal leaf, in selection order: `path`
  (character, the complete column path), `physical_type` (character), and
  `precision` and `scale` (integer; a missing scale is 0). A caller that has
  vetted the columns, for example ones with `precision <= 15`, muffles it with
  `withCallingHandlers(qio_message_decimal_double = ...)` and
  `invokeRestart("muffleMessage")`. Columns the selection excludes, and nested
  leaves the read skips, are not listed; nested leaves it reads are. (#74)
- Keep precision, scale, and storage visible in `schema()` and `read_plan()`.
- Returning the unscaled integer, or the raw bytes, is not an option: both are
  silently the wrong quantity rather than an approximation of the right one.

When exact decimals are supported, which no release yet schedules:

- Return exact fixed-point character, preserving declared trailing zeroes, and
  never route the unscaled integer through `double`.
- Decimal writes take character input plus explicit precision and scale. Parse
  exactly and reject malformed, inexact, or out-of-range values before creating
  the output file.

### Nested release boundary

v0.1.x read and wrote flat schemas only, omitting nested leaves with one
message ("deferred to qio 0.2.0"). Since 0.2.0 reads follow
[Nested values](#nested-values); writes stay flat.

- If nothing is selected, preserve rows in zero-column results and batches.
- Reject nested input and nested writer schemas before creating or truncating
  output.
- A list-column containing one raw scalar per row may still represent flat
  `BYTE_ARRAY`; it is not a Parquet nested type.
- Columns that share a path (Arrow writes duplicate top-level names) are
  converted by leaf index, never by name (#44).

## Implementation sequence

1. **Shared planning:** keep allocation, null handling, copying, and logical
   conversion behind one schema-driven plan; generate mapping documentation
   from the registry.
2. **Core scalars:** `DATE`, UTC `TIMESTAMP`, explicit `INT64`/`FLOAT` writes,
   and read-only `INT96` are done. Add 64-bit read modes and boundary fixtures.
3. **Binary and text:** separate bytes from text; add fixed binary, UUID, JSON,
   BSON, enum, and float16.
4. **Exact decimal:** support every physical storage form and explicit writes.
5. **Remaining temporal/integer types:** finish timezone, `TIME`, and
   integer-width annotations. `INTERVAL` needs no work here: step 3 already
   returns its 12 bytes exactly.
6. **Nested values:** reads of structs, maps and lists of repetition level 1,
   with null variants and parent-path projection, are done (0.2.0, #73);
   deeper shapes, `walk_batches()` and writes remain.
7. **Extensions:** structured variant and geospatial interpretation, and a
   dedicated interval class.

The roadmap tracks scheduling; this order records type dependencies. Steps 1
to 5 shipped in v0.1.0 except exact decimals and decimal writes (step 4), and
step 6 in 0.2.0; those and step 7 are not yet scheduled.

## Compatibility

New logical interpretation can change the class of a file qio already decodes
physically. Record such changes in `NEWS.md`, cover them with cross-writer
fixtures, and release them deliberately. When a better mapping would be lossy
or ambiguous, keep an exact fallback or reject it explicitly.
