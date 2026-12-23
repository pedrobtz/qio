# What qio does not do

The vendored `carquet` library implements more of the Parquet
specification than qio exposes. This topic records what is deliberately
left out and why, so an absent function reads as a decision rather than
an oversight.

## Not exposed

- Deeply nested columns:

  Since 0.2.0 structs, and `LIST` and `MAP` columns of plain values, are
  read (see the "Nested columns" section of
  [`collect()`](https://pedrobtz.github.io/qio/reference/collect.md)).
  Anything with a repetition level above 1 – a list of structs, a list
  of lists, a map with struct values – and legacy list encodings, bare
  repeated fields and `VARIANT` are skipped with one message, never
  flattened.
  [`walk_batches()`](https://pedrobtz.github.io/qio/reference/walk_batches.md)
  reads flat columns only, and
  [`write_parquet()`](https://pedrobtz.github.io/qio/reference/write_parquet.md)
  writes flat columns only.

- Predicate pushdown and page filters:

  carquet can skip pages using statistics. qio reads whole columns.
  Filtering happens in R, after the read, where the answer does not
  depend on a writer's honesty about its own statistics.

- Writing bloom filters and page indexes:

  Both can be *read*:
  [`bloom_filter_may_contain()`](https://pedrobtz.github.io/qio/reference/bloom_filter_may_contain.md)
  tests membership and
  [`page_index()`](https://pedrobtz.github.io/qio/reference/page_index.md)
  reports per-page bounds and locations. Neither is written, because the
  writer options that control them belong to the writer configuration
  that is not yet supported (below).

- Reading back a declared sort order:

  [`write_parquet()`](https://pedrobtz.github.io/qio/reference/write_parquet.md)
  can record one with `sorted_by`, but carquet exposes no way to read it
  back, so qio cannot report the declaration in a file it did not write.

- Encryption:

  Files with an encrypted footer are rejected by
  [`validate_parquet()`](https://pedrobtz.github.io/qio/reference/validate_parquet.md)
  and cannot be read.

- External column metadata:

  Modelled by carquet but not implemented there; the API returns "not
  implemented".

- Writer tuning:

  Dictionary encoding, per-column encodings, page sizes, checksums, and
  index generation are carquet options that qio does not surface. A
  reusable writer configuration that would carry them is not yet
  supported, rather than guessed at now.

- Geospatial and variant types:

  Read as their physical storage, without interpretation. `GEOMETRY` and
  `GEOGRAPHY` columns are written from well-known binary and their
  geospatial statistics read with
  [`geospatial_statistics()`](https://pedrobtz.github.io/qio/reference/geospatial_statistics.md),
  but qio does not parse the geometries.

- Partial reads over HTTP:

  A URL is supported by downloading the whole file to the session
  temporary directory first, so selecting columns or row groups saves
  decoding but not transfer. Reading only the footer and the chosen
  column chunks needs HTTP range requests, and carquet accepts input
  only as a path, a `FILE*`, or a buffer – there is no way to supply
  read and seek callbacks, so there is no seam for range requests to
  reach it. That needs a custom IO interface in carquet itself, and is
  not yet supported.

## Boundaries that are not carquet's

Some limits come from R rather than from Parquet. A single result cannot
exceed `.Machine$integer.max` rows. `INT64` columns lose precision
beyond 2^53 unless read as
[bit64::integer64](https://bit64.r-lib.org/reference/bit64-package.html).
R's `integer` reserves `-2147483648` for `NA`, so a Parquet `INT32`
holding that value reads as `NA` with a warning. See
[qio-types](https://pedrobtz.github.io/qio/reference/qio-types.md) and
[`collect()`](https://pedrobtz.github.io/qio/reference/collect.md) for
the details.

## See also

[`column_chunks()`](https://pedrobtz.github.io/qio/reference/column_chunks.md),
[`validate_parquet()`](https://pedrobtz.github.io/qio/reference/validate_parquet.md),
[`collect()`](https://pedrobtz.github.io/qio/reference/collect.md)
