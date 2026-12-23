#' Open a Parquet file
#'
#' Opens a Parquet file for inexpensive metadata inspection and selective,
#' batched reading. The returned handle is valid only in the current R session.
#'
#' @param file Path to a Parquet file, or an `http://`, `https://`,
#'   `ftp://`, `ftps://` or `file://` URL. A URL is downloaded to the session
#'   temporary directory in full before any of it is read; the copy is removed
#'   by [close_parquet()], so a handle opened from a URL must be closed to
#'   reclaim the space. See [qio-limitations].
#' @param mmap Use memory-mapped input. On Windows a path the active code page
#'   cannot represent is read with buffered input instead, because only the
#'   mapped path needs a name that page can express. The result is the same.
#' @param verify_checksums Verify Parquet page checksums when present.
#' @param threads Number of reader threads. `NULL` (the default) and `0` both
#'   use two threads. Larger explicit values are honored in ordinary use and
#'   capped at two when R requests CRAN-compatible core limits. [collect()]
#'   decodes columns in parallel either way: a mapped file shares one reader,
#'   and a buffered one gives each worker its own. Pass `threads = 1` to force
#'   serial reads.
#'
#' @return A `qio_parquet_file` object. Close it with [close_parquet()].
#'
#' @seealso [collect()] and [walk_batches()] to read from the handle,
#'   [close_parquet()] to release it, [schema()] and [metadata()] to inspect it
#'   without reading, and [read_parquet()] for a whole file in one call.
#' @export
#' @examples
#' path <- tempfile(fileext = ".parquet")
#' write_parquet(mtcars, path)
#' pf <- open_parquet(path)
#' dim(pf)
#' close_parquet(pf)
open_parquet <- function(
  file,
  mmap = FALSE,
  verify_checksums = TRUE,
  threads = NULL
) {
  file <- qio_file_path(file)
  # A downloaded copy belongs to the handle from here on: it must outlive
  # open_parquet() and is removed by close_parquet(). If opening fails there is
  # no handle to own it, so it is removed on the way out instead.
  temporary <- if (isTRUE(attr(file, "qio_downloaded"))) as.character(file)
  opened <- FALSE
  on.exit(
    if (!opened && !is.null(temporary)) qio_remove_temp(temporary),
    add = TRUE
  )
  attributes(file) <- NULL

  mmap <- qio_flag(mmap, "mmap")
  verify_checksums <- qio_flag(verify_checksums, "verify_checksums")
  threads <- qio_threads(threads)

  file <- .Call(
    C_qio_parquet_open,
    file,
    mmap,
    verify_checksums,
    threads
  )
  class(file) <- "qio_parquet_file"
  if (!is.null(temporary)) {
    attr(file, "qio_downloaded") <- temporary
  }
  opened <- TRUE
  file
}

#' Close a Parquet file
#'
#' Explicitly releases the native resources owned by an open Parquet handle.
#' Closing an already closed handle has no effect.
#'
#' @param x A `qio_parquet_file` object.
#'
#' @return `x`, invisibly.
#'
#' @seealso [open_parquet()]
#' @export
#' @examples
#' path <- tempfile(fileext = ".parquet")
#' write_parquet(mtcars, path)
#' pf <- open_parquet(path)
#' close_parquet(pf)
close_parquet <- function(x) {
  .Call(C_qio_parquet_close, x)
  # Only a copy qio downloaded is removed, and unlink() on an already-removed
  # file is a no-op, so closing twice stays harmless.
  temporary <- attr(x, "qio_downloaded")
  if (!is.null(temporary)) {
    qio_remove_temp(temporary)
  }
  invisible(x)
}

#' Inspect a Parquet schema
#'
#' Reports every physical leaf column in the file, in file order.
#'
#' **`name` and `path` are not interchangeable.** `name` is the bare leaf name
#' and is not unique: two leaves under different parents may share one, and a
#' map's key/value leaves routinely do. `path` is the complete dotted path and
#' is what identifies a column everywhere else in qio -- [collect()],
#' [read_parquet()], [walk_batches()], and [bloom_filter_may_contain()] all
#' select by path, and [column_chunks()], [column_statistics()], and
#' [page_index()] report it under the same name.
#'
#' @param x A `qio_parquet_file` object.
#' @param ... Reserved for future use.
#'
#' @return A data frame with one row per physical leaf column and the columns:
#'   \describe{
#'     \item{`column`}{1-based physical column index.}
#'     \item{`name`}{Bare leaf name; not unique. See Details.}
#'     \item{`path`}{Complete dotted path; unique, and what selection uses.}
#'     \item{`physical_type`}{Parquet physical type.}
#'     \item{`logical_type`}{Logical annotation, or `NA` when absent.}
#'     \item{`logical_details`}{Annotation parameters, such as a timestamp unit
#'       or a decimal precision and scale; `NA` when there are none.}
#'     \item{`repetition_type`}{`"REQUIRED"`, `"OPTIONAL"`, or `"REPEATED"`.}
#'     \item{`type_length`}{Declared width of a `FIXED_LEN_BYTE_ARRAY`, else 0.}
#'     \item{`max_definition_level`}{Above 0 when the leaf is nullable.}
#'     \item{`max_repetition_level`}{Above 0 when the leaf is repeated.}
#'   }
#'
#'   For a nested file the data frame also carries the file's group structure
#'   in an attribute, which [read_plan()] uses to place each leaf in its
#'   struct, `LIST` or `MAP`. A schema data frame without it, or one whose
#'   rows were reordered or subset, reads its nested leaves as not
#'   collectible.
#'
#' @seealso [read_plan()] for the R type each column will produce,
#'   [column_chunks()] for how each is stored, and [parquet_type_mapping()] for
#'   the physical fallbacks.
#' @export
#' @examples
#' path <- tempfile(fileext = ".parquet")
#' write_parquet(mtcars, path)
#' pf <- open_parquet(path)
#' schema(pf)
#' close_parquet(pf)
schema <- function(x, ...) {
  UseMethod("schema")
}

#' @rdname schema
#' @export
schema.qio_parquet_file <- function(x, ...) {
  qio_empty_dots(...)
  out <- .Call(C_qio_parquet_schema, x)
  # A nested file carries its schema tree, which read_plan() needs to place
  # each leaf in its struct, MAP or LIST. A flat file has none to carry.
  if (any(out$path != out$name | out$max_repetition_level > 0L)) {
    attr(out, "qio_nodes") <- qio_schema_nodes(x)
  }
  out
}

#' Inspect Parquet row groups
#'
#' @param x A `qio_parquet_file` object.
#' @param ... Reserved for future use.
#'
#' @return A data frame with one row per row group and the columns:
#'   \describe{
#'     \item{`row_group`}{1-based row-group ID, which is what `row_groups =`
#'       selects on in [collect()], [read_parquet()], and [walk_batches()].}
#'     \item{`rows`}{Rows in the group.}
#'     \item{`compressed_bytes`, `uncompressed_bytes`}{Total size of the group's
#'       column chunks on disk and after decompression.}
#'   }
#'
#'   Counts and sizes are doubles rather than integers, because a row group can
#'   exceed `.Machine$integer.max`.
#' @seealso [column_chunks()] for the same sizes per column, and
#'   [column_statistics()] for what the writer claims about each chunk.
#' @export
#' @examples
#' path <- tempfile(fileext = ".parquet")
#' write_parquet(mtcars, path)
#' pf <- open_parquet(path)
#' row_groups(pf)
#' close_parquet(pf)
row_groups <- function(x, ...) {
  UseMethod("row_groups")
}

#' @rdname row_groups
#' @export
row_groups.qio_parquet_file <- function(x, ...) {
  qio_empty_dots(...)
  .Call(C_qio_parquet_row_groups, x)
}

#' Inspect Parquet footer metadata
#'
#' Duplicate keys are preserved in their original order.
#'
#' @param x A `qio_parquet_file` object.
#' @param ... Reserved for future use.
#'
#' @return A data frame with `key` and `value` columns.
#' @export
#' @examples
#' path <- tempfile(fileext = ".parquet")
#' write_parquet(mtcars, path)
#' pf <- open_parquet(path)
#' metadata(pf)
#' close_parquet(pf)
metadata <- function(x, ...) {
  UseMethod("metadata")
}

#' @rdname metadata
#' @export
metadata.qio_parquet_file <- function(x, ...) {
  qio_empty_dots(...)
  .Call(C_qio_parquet_metadata, x)
}

#' Collect data from a Parquet file
#'
#' Columns are returned in requested order. Row groups are always returned in
#' their physical file order, even if their selector is not sorted.
#'
#' `collect()` returns the whole selection, so `batch_size` does not bound the
#' result; use [walk_batches()] for that. It does bound the scratch memory the
#' reader allocates while decoding string and binary columns, which would
#' otherwise scale with the largest selected row group rather than with
#' anything the caller controls. Smaller batches lower peak memory and cost a
#' little throughput on dictionary-encoded text.
#'
#' Nested columns are read since qio 0.2.0; see the "Nested columns" section.
#'
#' @section Nested columns:
#' A top-level Parquet group becomes one column of the result, named by its
#' field name:
#'
#' * A **struct** is a data-frame column with one column per field (structs
#'   nest to any depth). A null struct and a struct whose fields are all null
#'   both have `NA` in every field, so an optional struct carries which rows
#'   are null; [is_null_struct()] returns them.
#' * A **`LIST`** is a list-column with one vector per row: `NULL` for a null
#'   list, a zero-length vector for an empty one, and `NA` for a null element.
#'   A list of binary values is a list of lists of raw vectors.
#' * A **`MAP`** is a list-column with one data frame per row, its columns
#'   always named `key` and `value`: `NULL` for a null map, a zero-row data
#'   frame for an empty one. Keys need not be strings or unique, so a map is
#'   not a named vector.
#'
#' Under a null struct every field is `NA` and every list or map `NULL`.
#' Elements, keys, values and fields get the same R types as flat columns, and
#' `int64`, `time` and `tz` apply to them.
#'
#' `columns` takes the complete path of a leaf or of a group. A leaf path, such
#' as `"add.path"`, returns its top-level struct with only the selected fields,
#' in schema order, and keeps the struct's null rows; a group path selects
#' every leaf under it. A `LIST` or `MAP` is selected whole by its own path:
#' a path inside one (`"add.tags.key_value.key"`) is an error naming the path
#' to use. Top-level columns come in the order they are first named.
#'
#' qio reads lists and maps whose elements, keys and values are not themselves
#' lists, maps or structs (a repetition level of at most 1). Anything deeper --
#' a list of structs, a list of lists, a map with struct values, legacy
#' two-level lists, bare repeated fields and `VARIANT` -- is never flattened:
#' read with every column, or through an ancestor, it is left out with one
#' message of class `qio_message_nested_skipped`, whose `columns` field is a
#' data frame of the leaves left out with their `group` and `reason`; named in
#' `columns`, it is an error. [read_plan()] marks such leaves not collectible
#' and says why. [walk_batches()] reads flat columns only.
#'
#' @section Decimal columns:
#' A `DECIMAL` column is read as `double` with its scale applied, so its values
#' may be inexact. The unscaled integer survives the conversion only while it
#' is within `[-2^53, 2^53]`, which every `DECIMAL(p, s)` with `p <= 15`
#' satisfies; the result is then the `double` nearest the decimal. A read that
#' selects any decimal column signals one message, of class
#' `qio_message_decimal_double` (inheriting from `message` and `condition`),
#' however many columns, row groups or batches it covers.
#' Its `columns` field is a data frame with one row per selected decimal
#' column: `path` (the complete column path), `physical_type`, and integer
#' `precision` and `scale`. A caller that has checked those columns can
#' silence exactly this message:
#'
#' ```r
#' withCallingHandlers(
#'   collect(pf),
#'   qio_message_decimal_double = function(m) {
#'     if (all(m$columns$precision <= 15L)) invokeRestart("muffleMessage")
#'   }
#' )
#' ```
#'
#' @section Conditions:
#' Selection and nested-read errors have classes, each inheriting from
#' `qio_error`, `error` and `condition`, so a caller can tell them apart
#' without matching the wording:
#'
#' * `qio_error_unknown_column`: a path in `columns` names no column or group.
#' * `qio_error_ambiguous_column`: a path names more than one leaf or group.
#' * `qio_error_nested_unsupported`: a path names a leaf or group whose shape
#'   qio does not read, such as a list of structs.
#' * `qio_error_nested_path`: a path inside a `LIST` or `MAP`, which must be
#'   selected whole, or a group that holds no columns.
#' * `qio_error_stale_null_mask`: raised by [is_null_struct()] when a struct's
#'   null mask no longer matches its rows.
#' * `qio_error_internal`: a consistency check failed; please report it.
#'
#' @param x A `qio_parquet_file` object.
#' @param ... Reserved for future use.
#' @param columns Character vector of complete column paths, or `NULL` for all
#'   columns. Paths are matched exactly as [schema()] and [names()] report
#'   them, dot-separated for nested leaves, and never by leaf name alone: two
#'   leaves may share a name under different parents. A path may also name a
#'   group, which selects every leaf under it; see "Nested columns". An unknown
#'   path is an error, and so is a path matching more than one leaf or group.
#' @param row_groups Integer vector of 1-based row-group IDs, or `NULL` for all
#'   row groups.
#' @param batch_size Positive number of rows decoded at a time. It bounds the
#'   reader's scratch memory, not the size of the result (see Details);
#'   [walk_batches()] additionally uses it as the size of each batch.
#' @param int64 How 64-bit integer columns reach R. `"double"` (the default)
#'   is exact from `-2^53` through `2^53` and returns `NA` outside it.
#'   `"integer64"` returns [bit64::integer64], which needs the suggested
#'   `bit64` package and covers the signed 64-bit range **except its lowest
#'   value**: `bit64` reserves `-9223372036854775808` as its own `NA`, so a
#'   column storing `INT64_MIN` reads as `NA` in either mode. Either way values
#'   that cannot be represented become `NA`, and one warning naming the column
#'   is emitted for each column that lost values -- once per column, however
#'   many values, row groups, or batches were affected, and never for a column
#'   that lost nothing. Unsigned 64-bit columns are never returned as negative
#'   numbers.
#' @param time How `TIME` columns reach R: `"numeric"` (the default) returns
#'   seconds since midnight, `"hms"` returns [hms::hms] and needs the suggested
#'   `hms` package. Neither returns `POSIXct`, because a time of day is not an
#'   instant.
#' @param tz Time zone name, `"UTC"` by default. A UTC-adjusted `TIMESTAMP` is
#'   an instant, so `tz` changes only how it prints. A non-UTC `TIMESTAMP` is a
#'   wall clock with no zone stored, so its civil components are interpreted in
#'   `tz`; base R decides ambiguous and nonexistent times at daylight-saving
#'   boundaries. The machine's local zone is never used implicitly.
#' @param verbose Report what the read is about to do before doing it: the
#'   rows, columns, and row groups selected, the batch size, and the resolved
#'   [read_plan()] for the selected columns only -- not for the whole file, so
#'   it answers "what am I about to get". Written with `message()`, so it goes
#'   to stderr and `suppressMessages()` silences it.
#'
#' @return A data frame. Nested columns are data-frame and list columns; see
#'   the "Nested columns" section.
#'
#' @seealso [open_parquet()] for the handle and for `mmap` and `threads`,
#'   [walk_batches()] to process a file that does not fit in memory,
#'   [read_plan()] to preview the R type of every column, and [read_parquet()],
#'   which is [open_parquet()] plus `collect()` for a whole file.
#' @export
#' @examples
#' path <- tempfile(fileext = ".parquet")
#' write_parquet(mtcars, path)
#' pf <- open_parquet(path)
#' collect(pf, columns = c("mpg", "cyl"))
#' close_parquet(pf)
collect <- function(x, ...) {
  UseMethod("collect")
}

#' @rdname collect
#' @export
collect.qio_parquet_file <- function(
  x,
  ...,
  columns = NULL,
  row_groups = NULL,
  batch_size = 65536L,
  int64 = c("double", "integer64"),
  time = c("numeric", "hms"),
  tz = "UTC",
  verbose = FALSE
) {
  qio_empty_dots(...)
  verbose <- qio_flag(verbose, "verbose")
  options <- qio_read_options(int64 = int64, time = time, tz = tz)
  file_schema <- schema(x)
  plan <- read_plan(
    file_schema,
    int64 = options$int64,
    time = options$time,
    tz = options$tz
  )
  layout <- qio_plan_layout(file_schema)
  items <- qio_select(plan, qio_columns(columns), layout)
  leaves <- qio_item_leaves(items)
  qio_message_decimal(file_schema, plan, leaves)
  row_groups <- qio_row_groups(row_groups)
  batch_size <- qio_whole_number(batch_size, "batch_size", minimum = 1L)
  if (verbose) {
    qio_message_plan(x, plan, leaves, row_groups, batch_size)
  }
  is_flat <- vapply(items, function(item) item$flat, logical(1))
  flat <- qio_item_leaves(items[is_flat])
  result <- .Call(
    C_qio_parquet_collect,
    x,
    qio_native_columns(plan, flat),
    row_groups,
    batch_size,
    qio_int64_code(options),
    qio_column_kinds(plan, flat)
  )
  result <- qio_apply_plan(result, plan, flat)
  if (all(is_flat)) {
    return(result)
  }

  # Nested columns are read leaf by leaf and assembled in R, then placed among
  # the flat ones in the order the selection gave.
  rows <- .row_names_info(result, 2L)
  flags <- new.env(parent = emptyenv())
  flags$int32 <- character()
  flags$int64 <- character()
  out <- vector("list", length(items))
  out[is_flat] <- unclass(result)
  for (k in which(!is_flat)) {
    out[[k]] <- qio_read_nested_item(
      x,
      items[[k]],
      plan,
      file_schema,
      layout,
      row_groups,
      qio_int64_code(options),
      rows,
      flags
    )
  }
  qio_warn_nested_coercion(flags, options)
  qio_frame(
    out,
    vapply(items, function(item) item$name, character(1)),
    rows
  )
}

#' Walk over batches from a Parquet file
#'
#' Calls `FUN(batch, index, ...)` for every batch. Each batch is an independent
#' data frame and can be retained by the callback when desired. Callback return
#' values are discarded.
#'
#' @inheritParams collect
#' @param FUN Function called with a data frame and a 1-based global batch
#'   index, followed by `...`.
#' @param ... Passed on to `FUN` after the batch and its index. This differs
#'   from [collect()], where `...` must be empty: here it is how a callback
#'   receives extra arguments. Every argument after it is still name-only.
#' @param batch_size Positive number of rows decoded per batch.
#'
#' @return `x`, invisibly.
#'
#' @section Nested columns:
#' `walk_batches()` reads flat columns only. Nested columns it would select,
#' through `columns` or by default, are left out with one message of class
#' `qio_message_nested_skipped`; [collect()] reads them.
#'
#' @section Decimal columns:
#' Decimal columns are read as `double`, and one
#' `qio_message_decimal_double` message per call (not per batch) lists them;
#' see the "Decimal columns" section of [collect()].
#'
#' @seealso [collect()] for the same selection returned as one data frame, and
#'   [open_parquet()] for the handle.
#' @export
#' @examples
#' path <- tempfile(fileext = ".parquet")
#' write_parquet(mtcars, path)
#' pf <- open_parquet(path)
#' walk_batches(pf, function(batch, index) print(head(batch)))
#' close_parquet(pf)
walk_batches <- function(
  x,
  FUN,
  ...,
  columns = NULL,
  row_groups = NULL,
  batch_size = 65536L,
  int64 = c("double", "integer64"),
  time = c("numeric", "hms"),
  tz = "UTC",
  verbose = FALSE
) {
  if (!is.function(FUN)) {
    stop("`FUN` must be a function.", call. = FALSE)
  }
  verbose <- qio_flag(verbose, "verbose")
  options <- qio_read_options(int64 = int64, time = time, tz = tz)
  file_schema <- schema(x)
  plan <- read_plan(
    file_schema,
    int64 = options$int64,
    time = options$time,
    tz = options$tz
  )
  items <- qio_select(
    plan,
    qio_columns(columns),
    qio_plan_layout(file_schema),
    nested = FALSE
  )
  leaves <- qio_item_leaves(items)
  columns <- qio_native_columns(plan, leaves)
  qio_message_decimal(file_schema, plan, leaves)
  row_groups <- qio_row_groups(row_groups)
  batch_size <- qio_whole_number(batch_size, "batch_size", minimum = 1L)
  if (verbose) {
    qio_message_plan(x, plan, leaves, row_groups, batch_size)
  }
  callback <- function(batch, index) {
    FUN(qio_apply_plan(batch, plan, leaves), index, ...)
  }
  .Call(
    C_qio_parquet_walk,
    x,
    columns,
    row_groups,
    batch_size,
    callback,
    qio_int64_code(options),
    qio_column_kinds(plan, columns)
  )
  invisible(x)
}

#' @export
dim.qio_parquet_file <- function(x) {
  .Call(C_qio_parquet_dim, x)
}

#' @export
names.qio_parquet_file <- function(x) {
  .Call(C_qio_parquet_names, x)
}

#' @export
print.qio_parquet_file <- function(x, ...) {
  qio_empty_dots(...)
  path <- .Call(C_qio_parquet_path, x)
  if (!.Call(C_qio_parquet_is_open, x)) {
    cat("<qio_parquet_file [closed]>\n", path, "\n", sep = "")
    return(invisible(x))
  }

  dimensions <- dim(x)
  groups <- nrow(row_groups(x))
  cat(
    "<qio_parquet_file>\n",
    path,
    "\n",
    format(dimensions[[1L]], scientific = FALSE),
    " rows x ",
    format(dimensions[[2L]], scientific = FALSE),
    " columns; ",
    groups,
    if (groups == 1L) " row group\n" else " row groups\n",
    sep = ""
  )
  invisible(x)
}

# Schemes qio will fetch. Anything else -- including a bare "example.com/x" or
# a Windows drive letter such as "C:/data.parquet" -- is a local path, which is
# why this matches a scheme followed by "://" rather than looking for a colon.
qio_url_schemes <- "^(https?|ftps?|file)://"

qio_is_url <- function(x) {
  grepl(qio_url_schemes, x, ignore.case = TRUE)
}

# Fetch a remote file into the session temp directory and return its path.
#
# The whole file is downloaded before any of it is read. That is not a
# shortcut that a later version optimizes away column by column: carquet reads
# from a path, a FILE* or a buffer, and exposes no way to supply read and seek
# callbacks, so there is no seam through which HTTP range requests could reach
# it. Reading only the footer and the selected column chunks needs a custom IO
# interface added to carquet itself; see `.agents/roadmap.md`.
qio_download <- function(url) {
  destination <- tempfile(fileext = ".parquet")
  complete <- FALSE
  on.exit(if (!complete) qio_remove_temp(destination), add = TRUE)

  message(
    "Downloading '",
    url,
    "'; qio reads Parquet from local files, so the whole file is fetched ",
    "before any of it is read."
  )

  status <- tryCatch(
    utils::download.file(url, destination, mode = "wb", quiet = TRUE),
    error = function(e) {
      stop(
        "Could not download '",
        url,
        "': ",
        conditionMessage(e),
        call. = FALSE
      )
    }
  )
  if (!identical(as.integer(status), 0L)) {
    stop(
      "Could not download '",
      url,
      "': download.file() reported status ",
      status,
      ".",
      call. = FALSE
    )
  }
  if (!file.exists(destination)) {
    stop(
      "Could not download '",
      url,
      "': no file was written.",
      call. = FALSE
    )
  }

  complete <- TRUE
  destination
}

# Remove a temporary copy qio downloaded.
#
# Windows refuses to delete a file that is still open, so every caller must
# close its connections and handles on the copy *before* this runs. `on.exit()`
# expressions run in the order they were added, which makes an unlink
# registered early run first; a caller that opens the file later must do its
# work in a separate frame so that frame's cleanup finishes first. Deleting an
# open file succeeds everywhere else, so getting this wrong leaks a file on
# Windows alone.
qio_remove_temp <- function(path) {
  unlink(path)
  invisible(NULL)
}

# Resolve a user-supplied location to a readable local path. A URL is fetched
# first and the result carries `qio_downloaded`, which tells the caller it owns
# a temporary copy and must remove it. A local path is returned unchanged and
# carries no attribute, so nothing qio did not create is ever unlinked.
qio_file_path <- function(file) {
  if (!is.character(file) || length(file) != 1L || is.na(file)) {
    stop("`file` must be a single file path or URL.", call. = FALSE)
  }
  if (qio_is_url(file)) {
    downloaded <- qio_download(file)
    attr(downloaded, "qio_downloaded") <- TRUE
    return(downloaded)
  }
  file <- path.expand(file)
  if (!file.exists(file)) {
    stop("File does not exist: ", file, call. = FALSE)
  }
  file
}

# `NULL` and `0` both use the policy-safe default. Explicitly asking for more is
# useful for local workloads, but CRAN sets `_R_CHECK_LIMIT_CORES_` while it
# checks a package and requires that request to win over package arguments.
qio_threads <- function(threads) {
  if (is.null(threads)) {
    threads <- 2L
  } else {
    threads <- qio_whole_number(threads, "threads", minimum = 0L)
    if (threads == 0L) {
      threads <- 2L
    }
  }

  limit_cores <- tolower(Sys.getenv("_R_CHECK_LIMIT_CORES_", unset = ""))
  if (nzchar(limit_cores) && limit_cores != "false") {
    threads <- min(threads, 2L)
  }
  threads
}

qio_flag <- function(x, name) {
  if (!is.logical(x) || length(x) != 1L || is.na(x)) {
    stop("`", name, "` must be `TRUE` or `FALSE`.", call. = FALSE)
  }
  x
}

qio_whole_number <- function(x, name, minimum) {
  if (
    !is.numeric(x) ||
      length(x) != 1L ||
      is.na(x) ||
      !is.finite(x) ||
      x < minimum ||
      x > .Machine$integer.max ||
      x != trunc(x)
  ) {
    stop(
      "`",
      name,
      "` must be a whole number between ",
      minimum,
      " and ",
      .Machine$integer.max,
      ".",
      call. = FALSE
    )
  }
  as.integer(x)
}

qio_columns <- function(columns) {
  if (is.null(columns)) {
    return(NULL)
  }
  if (!is.character(columns) || anyNA(columns)) {
    stop(
      "`columns` must be a character vector without missing values.",
      call. = FALSE
    )
  }
  if (anyDuplicated(columns)) {
    stop("`columns` must not contain duplicates.", call. = FALSE)
  }
  columns
}

# The leaves of a list of output items, in output order.
qio_item_leaves <- function(items) {
  as.integer(unlist(lapply(items, function(item) item$leaves)))
}

# What the native layer is passed for a selection of flat leaves: NULL for
# every column of the file in schema order, which takes its all-columns path,
# or the 1-based leaf indexes.
qio_native_columns <- function(plan, leaves) {
  if (identical(leaves, seq_len(nrow(plan)))) NULL else leaves
}

# One code per selected column telling the native layer what R object to build.
# Must stay in step with the QIO_KIND_* constants in src/qio_file.c.
#
# The plan decides, and the native layer is told. A TIMESTAMP is physically
# INT64 but is a count of sub-second units, so applying the `int64` range rules
# would turn every nanosecond timestamp past 2^53 into NA; a UUID is physically
# a fixed byte array whose text form the plan produces. Inferring any of this
# from the schema in C would duplicate the plan and let the two drift.
qio_column_kinds <- function(plan, columns) {
  selected <- if (is.null(columns)) seq_len(nrow(plan)) else columns
  converter <- plan$converter[selected]
  kind <- rep(0L, length(selected)) # QIO_KIND_DEFAULT
  kind[converter %in% c("int64_double", "int64_bit64")] <- 1L # INT64
  kind[converter == "text"] <- 2L # TEXT
  # FLOAT16 is decoded as raw bytes and converted by the plan.
  kind[converter %in% c("binary", "float16")] <- 3L # BINARY
  # UUID text is formatted in C, where the bytes already are.
  kind[converter == "uuid"] <- 5L # UUID
  # Byte-array decimals need their raw bytes; integer-backed ones decode as
  # ordinary numbers and are scaled by the plan.
  kind[startsWith(converter, "decimal_binary_")] <- 3L # BINARY
  kind[converter == "uint32"] <- 4L # UINT32
  kind
}

# One message per read when decimal columns are present. qio reads them as
# double with the scale applied; exact fixed-point reads are not yet
# supported, so the values may be inexact and the user is told once. The
# message is a `qio_message_decimal_double` condition whose `columns` data
# frame lists the selected decimal leaves, so a caller that has vetted them can
# muffle exactly those. `schema` and `plan` have one row per leaf, in the same
# order, and `columns` is the leaf indexes qio_item_leaves() returned for the
# selection (NULL for every leaf). See .agents/TYPES.md, "Decimal".
qio_message_decimal <- function(schema, plan, columns) {
  selected <- if (is.null(columns)) seq_len(nrow(plan)) else columns
  decimal <- selected[which(startsWith(plan$converter[selected], "decimal_"))]
  n <- length(decimal)
  if (n == 0L) {
    return(invisible(NULL))
  }
  details <- qio_parse_decimal_details(schema$logical_details[decimal])
  affected <- data.frame(
    path = plan$path[decimal],
    physical_type = plan$physical_type[decimal],
    precision = details$precision,
    scale = details$scale,
    stringsAsFactors = FALSE
  )

  shown <- utils::head(affected, 5L)
  listed <- paste0(
    "`",
    shown$path,
    "` DECIMAL(",
    shown$precision,
    ", ",
    shown$scale,
    ")",
    collapse = ", "
  )
  if (n > nrow(shown)) {
    listed <- paste0(listed, ", and ", n - nrow(shown), " more")
  }
  text <- paste0(
    "Reading ",
    n,
    " Parquet DECIMAL column",
    if (n == 1L) "" else "s",
    " as double; values may be inexact: ",
    listed,
    ". Exact decimals are not yet supported.\n"
  )
  message(structure(
    class = c("qio_message_decimal_double", "message", "condition"),
    list(message = text, call = NULL, columns = affected)
  ))
  invisible(NULL)
}

# Report what a read is about to do: how much of the file it touches, and the
# resolved plan for the columns actually selected rather than for the whole
# file. Called after selection and validation so every number shown is the one
# the read will use.
#
# Routed through message() like the package's other read diagnostics, so it
# goes to stderr, is silenced by suppressMessages(), and never contaminates a
# result being piped or captured.
qio_message_plan <- function(x, plan, columns, groups, batch_size) {
  all_groups <- row_groups(x)
  chosen <- if (is.null(groups)) seq_len(nrow(all_groups)) else groups
  selected <- if (is.null(columns)) seq_len(nrow(plan)) else columns

  count <- function(n, singular) {
    paste0(
      format(n, big.mark = ",", scientific = FALSE),
      " ",
      singular,
      if (n == 1L) {
        ""
      } else {
        "s"
      }
    )
  }
  part <- function(n, total, singular) {
    if (n == total) {
      count(n, singular)
    } else {
      paste0(
        format(n, big.mark = ",", scientific = FALSE),
        " of ",
        count(
          total,
          singular
        )
      )
    }
  }

  header <- paste0(
    "Reading ",
    .Call(C_qio_parquet_path, x),
    "\n  ",
    count(sum(all_groups$rows[chosen]), "row"),
    ", ",
    part(length(selected), nrow(plan), "column"),
    ", ",
    part(length(chosen), nrow(all_groups), "row group"),
    "\n  batch size ",
    format(batch_size, big.mark = ",", scientific = FALSE)
  )

  body <- plan[
    selected,
    c("name", "physical_type", "logical_type", "r_type", "converter"),
    drop = FALSE
  ]
  # A note explains a fallback type, so it is only worth showing when one
  # of the selected columns actually carries one.
  if (any(!is.na(plan$note[selected]))) {
    body$note <- plan$note[selected]
  }
  # One message, not two: expect_message() and any handler that stops after the
  # first condition would otherwise let the table escape the header.
  message(paste(c(header, qio_format_table(body)), collapse = "\n"))
  invisible(NULL)
}

# Render a small data frame as aligned text, for message(). print() writes to
# stdout and capture.output() lives in utils, which the package does not
# import -- but neither is needed: format() pads a character vector to one
# common width, so passing each column together with its own header aligns the
# whole table in a single pass.
qio_format_table <- function(df) {
  columns <- lapply(names(df), function(name) {
    values <- as.character(df[[name]])
    values[is.na(values)] <- "-"
    format(c(name, values))
  })
  sub("\\s+$", "", paste0("  ", do.call(paste, c(columns, sep = "  "))))
}

qio_row_groups <- function(row_groups) {
  if (is.null(row_groups)) {
    return(NULL)
  }
  if (
    !is.numeric(row_groups) ||
      anyNA(row_groups) ||
      any(!is.finite(row_groups)) ||
      any(row_groups < 1) ||
      any(row_groups > .Machine$integer.max) ||
      any(row_groups != trunc(row_groups))
  ) {
    stop("`row_groups` must contain positive whole numbers.", call. = FALSE)
  }
  if (anyDuplicated(row_groups)) {
    stop("`row_groups` must not contain duplicates.", call. = FALSE)
  }
  as.integer(row_groups)
}

qio_empty_dots <- function(...) {
  dots <- list(...)
  if (length(dots)) {
    stop("`...` must be empty.", call. = FALSE)
  }
  invisible(NULL)
}

#' Inspect Parquet column chunks
#'
#' Reports how each column is stored in each row group: its physical type,
#' compression, sizes, encodings, and which optional structures are present.
#' One row per column per row group.
#'
#' @param x A `qio_parquet_file` object.
#' @param ... Reserved for future use.
#'
#' @return A data frame with one row per column chunk, ordered by row group and
#'   then by column, with the columns:
#'   \describe{
#'     \item{`row_group`}{1-based row-group ID, as [row_groups()] reports it.}
#'     \item{`column`}{1-based physical column index, as [schema()] reports it.}
#'     \item{`path`}{Complete dotted column path; see [schema()] for why this is
#'       the identifier rather than the bare leaf name.}
#'     \item{`physical_type`}{Parquet physical type of the leaf.}
#'     \item{`compression`}{Codec name, such as `"SNAPPY"` or `"UNCOMPRESSED"`.
#'       Set per chunk, so one file may mix codecs.}
#'     \item{`num_values`}{Values stored in the chunk, nulls included.}
#'     \item{`compressed_bytes`, `uncompressed_bytes`}{Size of the chunk on disk
#'       and after decompression. Equal for an uncompressed chunk.}
#'     \item{`encodings`}{Encodings the chunk declares, comma separated. A
#'       dictionary-encoded chunk typically lists `RLE_DICTIONARY` alongside the
#'       `PLAIN` its dictionary page uses.}
#'     \item{`dictionary_page`}{Whether the chunk has a dictionary page.}
#'     \item{`bloom_filter`}{Whether a bloom filter is present, which is what
#'       [bloom_filter_may_contain()] needs.}
#'     \item{`page_index`}{Whether a column index or an offset index is present;
#'       [page_index()] reports either.}
#'   }
#'
#'   Sizes and counts are doubles rather than integers, because a chunk can
#'   exceed `.Machine$integer.max`.
#' @seealso [column_statistics()], [row_groups()]
#' @export
#' @examples
#' path <- tempfile(fileext = ".parquet")
#' write_parquet(mtcars, path, row_group_size = 16)
#' pf <- open_parquet(path)
#' column_chunks(pf)
#' close_parquet(pf)
column_chunks <- function(x, ...) {
  UseMethod("column_chunks")
}

#' @rdname column_chunks
#' @export
column_chunks.qio_parquet_file <- function(x, ...) {
  qio_empty_dots(...)
  .Call(C_qio_parquet_column_chunks, x)
}

#' Inspect Parquet column statistics
#'
#' Reports the per-column, per-row-group statistics recorded in the file: value
#' and null counts, and the minimum and maximum bounds.
#'
#' These are **claims made by whoever wrote the file**, not facts qio verifies.
#' A reader that skips a row group on them is trusting that writer. qio does not
#' use them to skip anything.
#'
#' `min` and `max` are list columns, because one file can hold columns of
#' different types. Each element holds the bound decoded at the *physical*
#' level: an `INT64` bound stays a number rather than becoming a `POSIXct`, and
#' a decimal is not scaled, since a bound is a sort key rather than a value to
#' compute with. Text columns are the exception and decode to character. An
#' element is `NULL` when the bound is absent, or is present but the wrong width
#' for its type.
#'
#' @param x A `qio_parquet_file` object.
#' @param ... Reserved for future use.
#'
#' @return A data frame with one row per column chunk, ordered by row group and
#'   then by column, with the columns:
#'   \describe{
#'     \item{`row_group`}{1-based row-group ID, as [row_groups()] reports it.}
#'     \item{`column`}{1-based physical column index, as [schema()] reports it.}
#'     \item{`path`}{Complete dotted column path; see [schema()].}
#'     \item{`num_values`}{Values the statistics cover, nulls included.}
#'     \item{`null_count`}{Nulls the writer recorded, or `NA` when it recorded
#'       none. `NA` means unknown, not zero.}
#'     \item{`distinct_count`}{Distinct values the writer recorded, or `NA`.
#'       Most writers omit it, so `NA` is the common case.}
#'     \item{`min`, `max`}{List columns of physical-level bounds, one element
#'       per row; `NULL` when absent or undecodable. See Details.}
#'   }
#'
#'   Counts are doubles rather than integers, because a chunk can hold more
#'   values than `.Machine$integer.max`.
#' @seealso [column_chunks()], [row_groups()]
#' @export
#' @examples
#' path <- tempfile(fileext = ".parquet")
#' write_parquet(data.frame(n = 1:100), path, row_group_size = 25)
#' pf <- open_parquet(path)
#' stats <- column_statistics(pf)
#' stats[c("row_group", "path", "null_count")]
#' unlist(stats$min)
#' close_parquet(pf)
column_statistics <- function(x, ...) {
  UseMethod("column_statistics")
}

#' @rdname column_statistics
#' @export
column_statistics.qio_parquet_file <- function(x, ...) {
  qio_empty_dots(...)
  .Call(C_qio_parquet_column_statistics, x)
}

#' Inspect Parquet geospatial statistics
#'
#' Reports the GeospatialStatistics that writers record for `GEOMETRY` and
#' `GEOGRAPHY` columns: each column chunk's bounding box and the geometry
#' types it holds. One row per row group and geospatial column, whether or not
#' the chunk carries them, so a reader can choose row groups by box before
#' reading any data. qio's own writer records the geometry types for every
#' geospatial column, and a bounding box for `GEOMETRY`. It records no box for
#' `GEOGRAPHY`, whose edges are geodesics that a box of the vertices does not
#' bound, and neither box nor types for a chunk holding a value it cannot read
#' as WKB.
#'
#' Like [column_statistics()], the bounds are claims made by whoever wrote the
#' file. An `xmin` greater than `xmax` means the box wraps the antimeridian.
#'
#' @param x A `qio_parquet_file` object.
#' @param ... Reserved for future use.
#'
#' @return A data frame with one row per row group and geospatial column,
#'   ordered by row group, then column, with the columns:
#'   \describe{
#'     \item{`row_group`}{1-based row-group ID, as [row_groups()] reports it.}
#'     \item{`column`}{1-based physical column index, as [schema()] reports it.}
#'     \item{`path`}{Complete dotted column path; see [schema()].}
#'     \item{`xmin`, `xmax`, `ymin`, `ymax`}{The bounding box, or `NA` when
#'       none was recorded.}
#'     \item{`zmin`, `zmax`, `mmin`, `mmax`}{The Z and M ranges, or `NA` when
#'       the geometries have no such dimension or none was recorded.}
#'     \item{`geometry_types`}{A list column of the ISO WKB geometry type codes
#'       present (1 for a point, 1001 for a point with Z, ...), or `NULL` when
#'       none were recorded, which Parquet reads as unknown.}
#'   }
#' @seealso [column_statistics()], [parquet_schema()] for writing geospatial
#'   columns.
#' @export
#' @examples
#' path <- tempfile(fileext = ".parquet")
#' point <- function(x, y) {
#'   c(as.raw(1), writeBin(1L, raw(), size = 4, endian = "little"),
#'     writeBin(c(x, y), raw(), size = 8, endian = "little"))
#' }
#' df <- data.frame(id = 1:2)
#' df$geom <- list(point(1, 2), point(3, 4))
#' write_parquet(df, path, schema = parquet_schema(geom = "GEOMETRY"))
#' pf <- open_parquet(path)
#' geospatial_statistics(pf)
#' close_parquet(pf)
geospatial_statistics <- function(x, ...) {
  UseMethod("geospatial_statistics")
}

#' @rdname geospatial_statistics
#' @export
geospatial_statistics.qio_parquet_file <- function(x, ...) {
  qio_empty_dots(...)
  .Call(C_qio_parquet_geospatial_statistics, x)
}

#' Inspect Parquet page indexes
#'
#' Reports the per-page index of each column chunk: where each data page sits
#' in the file, which row it starts at, and the bounds and null count it
#' declares. One row per page.
#'
#' A page index is optional, and many writers omit it. Columns without one
#' contribute no rows, so a file with no page index at all returns a
#' zero-row data frame rather than an error. qio's own writer does not emit
#' page indexes; see [qio-limitations].
#'
#' Like [column_statistics()], the bounds are claims made by whoever wrote the
#' file. qio reports them and does not use them to skip pages.
#'
#' @param x A `qio_parquet_file` object.
#' @param ... Reserved for future use.
#'
#' @return A data frame with one row per page, ordered by row group, then
#'   column, then page, with the columns:
#'   \describe{
#'     \item{`row_group`}{1-based row-group ID, as [row_groups()] reports it.}
#'     \item{`column`}{1-based physical column index, as [schema()] reports it.}
#'     \item{`path`}{Complete dotted column path; see [schema()].}
#'     \item{`page`}{1-based page number within this column chunk, restarting at
#'       1 for every chunk.}
#'     \item{`first_row`}{0-based row within the row group where the page
#'       starts. The first page of a chunk is 0.}
#'     \item{`offset`}{Byte offset of the page from the start of the file.}
#'     \item{`compressed_bytes`}{Size of the page on disk.}
#'     \item{`null_count`}{Nulls on the page, or `NA` when not recorded.}
#'     \item{`null_page`}{Whether the page holds only nulls, in which case its
#'       bounds carry no information.}
#'     \item{`min`, `max`}{List columns of physical-level bounds, decoded as in
#'       [column_statistics()]; `NULL` when absent.}
#'   }
#'
#'   The two indexes are independent and either may be missing. `first_row`,
#'   `offset`, and `compressed_bytes` come from the offset index and are `NA`
#'   without it; `null_count`, `null_page`, `min`, and `max` come from the
#'   column index and are `NA` or `NULL` without it.
#' @seealso [column_statistics()], [column_chunks()]
#' @export
#' @examples
#' # qio does not write page indexes, so a file it wrote has none and the
#' # result is empty rather than an error.
#' path <- tempfile(fileext = ".parquet")
#' write_parquet(data.frame(n = 1:10), path)
#' pf <- open_parquet(path)
#' nrow(page_index(pf))
#' close_parquet(pf)
page_index <- function(x, ...) {
  UseMethod("page_index")
}

#' @rdname page_index
#' @export
page_index.qio_parquet_file <- function(x, ...) {
  qio_empty_dots(...)
  .Call(C_qio_parquet_page_index, x)
}

#' Test values against a Parquet bloom filter
#'
#' A bloom filter answers one question: is this value *definitely absent* from
#' the column chunk? It never proves presence. `FALSE` means the value is not
#' there; `TRUE` means it may be, and only reading can settle it.
#'
#' Values are matched against the column's physical type, because that is what
#' the writer hashed. A value qio cannot reduce to that type is an error rather
#' than a `FALSE`, which would read as "definitely absent".
#'
#' qio's own writer does not emit bloom filters; see [qio-limitations]. Use
#' [column_chunks()] to find out whether a chunk has one.
#'
#' @param x A `qio_parquet_file` object.
#' @param column A single complete column path, as [schema()] reports it in
#'   `path` and [names()] returns it -- not the bare `name`, which is not
#'   unique across a nested file.
#' @param values Values to test, in the column's stored units: whole numbers
#'   for integer columns (a `DECIMAL` as its unscaled integer, a `TIMESTAMP` in
#'   its unit), `bit64::integer64` for an exact 64-bit value, `Date` for a
#'   `DATE` column, numbers for floating-point columns, and character for
#'   byte-array columns. A fraction, an out-of-range value, or another class is
#'   an error. `NA` returns `NA`.
#' @param row_group Row group to test, 1-based. A bloom filter belongs to one
#'   column chunk, so it covers one row group.
#' @param ... Reserved for future use.
#'
#' @return A logical vector the length of `values`: `FALSE` where the value is
#'   definitely absent, `TRUE` where it may be present.
#' @seealso [column_chunks()]
#' @export
#' @examples
#' # qio's writer emits no bloom filters, so this uses a bundled file written
#' # by pyarrow. Its `key` column runs 0..3999 across four row groups.
#' path <- system.file("extdata", "bloom_sorted.parquet", package = "qio")
#' pf <- open_parquet(path)
#'
#' # Row group 1 holds keys 0..999. A present value may be present; absent
#' # values are ruled out, and never wrongly, because there are no false
#' # negatives.
#' bloom_filter_may_contain(pf, "key", c(42, 123456))
#'
#' # Which chunks even have a filter to test.
#' chunks <- column_chunks(pf)
#' chunks[chunks$row_group == 1, c("path", "bloom_filter")]
#'
#' close_parquet(pf)
bloom_filter_may_contain <- function(x, column, values, row_group = 1L, ...) {
  UseMethod("bloom_filter_may_contain")
}

#' @rdname bloom_filter_may_contain
#' @export
bloom_filter_may_contain.qio_parquet_file <- function(
  x,
  column,
  values,
  row_group = 1L,
  ...
) {
  qio_empty_dots(...)
  if (!is.character(column) || length(column) != 1L || is.na(column)) {
    stop("`column` must be a single column name.", call. = FALSE)
  }
  index <- match(column, names(x))
  if (is.na(index)) {
    stop("Unknown column: ", column, call. = FALSE)
  }
  row_group <- qio_whole_number(row_group, "row_group", minimum = 1L)
  leaf <- schema(x)[index, ]
  values <- qio_bloom_values(values, leaf, column)
  .Call(C_qio_parquet_bloom_check, x, index, values, row_group)
}

# Reduce `values` to the column's physical type exactly, or raise an error. A
# FALSE from a bloom filter reads as "definitely absent", so a value that only
# approximates the stored one (a fraction on an integer column, seconds against
# a microsecond TIMESTAMP, an out-of-range integer) must never reach the hash
# (#43). Integer columns get doubles of whole values, with unsigned values moved
# to the signed bit pattern the file stores; integer64 stays integer64, which
# the native side reinterprets exactly.
qio_bloom_values <- function(values, leaf, column) {
  physical <- leaf$physical_type
  if (!physical %in% c("INT32", "INT64")) {
    if (is.object(values) && !is.character(values)) {
      stop(
        "`values` for `",
        column,
        "` must be plain ",
        if (physical %in% c("BYTE_ARRAY", "FIXED_LEN_BYTE_ARRAY")) {
          "character"
        } else {
          "numeric"
        },
        " values, not ",
        class(values)[1L],
        ".",
        call. = FALSE
      )
    }
    return(values)
  }
  if (inherits(values, "integer64")) {
    if (physical != "INT64") {
      stop(
        "`values` for INT32 column `",
        column,
        "` must be numeric, not integer64.",
        call. = FALSE
      )
    }
    return(values)
  }
  is_date <- inherits(values, "Date") && identical(leaf$logical_type, "DATE")
  if (!is.numeric(values) && !is_date) {
    stop(
      "`values` for ",
      physical,
      " column `",
      column,
      "` must be numeric, not ",
      class(values)[1L],
      ".",
      call. = FALSE
    )
  }
  if (is.object(values) && !is_date) {
    stop(
      "`values` for ",
      physical,
      " column `",
      column,
      "` must be plain numbers in the column's stored units, not ",
      class(values)[1L],
      ". Use unclass() on a value already in those units.",
      call. = FALSE
    )
  }
  values <- as.double(unclass(values))
  unsigned <- identical(leaf$logical_type, "INTEGER") &&
    grepl("signed=false", leaf$logical_details, fixed = TRUE)
  bits <- if (physical == "INT32") 32 else 64
  lo <- if (unsigned) 0 else -2^(bits - 1)
  hi <- if (unsigned) 2^bits - 1 else 2^(bits - 1) - 1
  # Beyond 2^53 a double no longer names one integer.
  if (bits == 64) {
    lo <- max(lo, -2^53)
    hi <- min(hi, 2^53)
  }
  present <- !is.na(values)
  bad <- which(
    present &
      (!is.finite(values) | values != trunc(values) | values < lo | values > hi)
  )
  if (length(bad)) {
    at <- bad[1L]
    stop(
      "`values` element ",
      at,
      " is ",
      format(values[at], digits = 17),
      ", which is not a whole number in [",
      format(lo, digits = 17, scientific = FALSE),
      ", ",
      format(hi, digits = 17, scientific = FALSE),
      "] that ",
      if (unsigned) "unsigned " else "",
      physical,
      " column `",
      column,
      "` can hold exactly.",
      call. = FALSE
    )
  }
  if (unsigned) {
    wrap <- present & values >= 2^(bits - 1)
    values[wrap] <- values[wrap] - 2^bits
  }
  values
}

# Which read path the last operation took for each text column chunk, and a
# reset. Internal and undocumented: this exists so tests can tell the paths
# apart, because all three return identical data and a regression to the
# slowest one would otherwise be invisible. See src/qio_file.c.
qio_read_path_counters <- function() {
  .Call(C_qio_read_path_counters)
}
