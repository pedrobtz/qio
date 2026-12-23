# Canonical forms of nested columns for test-ci-nested-oracle.R, which compares
# qio with Apache Arrow's R package. Like that file, this one is left out of
# the tarball, so arrow never reaches R CMD check.
#
# Both readers' values are turned into one plain shape, row by row: a struct
# row is NULL or a named list of its fields, a LIST row NULL or the vector of
# its elements, a MAP row NULL or list(key, value), a scalar a length-one
# vector. Numbers become double and times their seconds, so the comparison is
# of values, not of the R classes each package picks.

canon_atomic <- function(x) {
  if (inherits(x, "integer64")) {
    return(as.double(as.character(x)))
  }
  if (inherits(x, c("POSIXct", "Date", "difftime", "hms"))) {
    return(as.double(unclass(x)))
  }
  if (is.numeric(x)) {
    return(as.double(x))
  }
  if (is.list(x)) {
    # Binary values: a raw vector, or NULL for a null value.
    stopifnot(all(vapply(x, function(v) is.null(v) || is.raw(v), logical(1))))
    return(lapply(x, function(v) if (is.null(v)) NULL else as.raw(v)))
  }
  attributes(x) <- NULL
  x
}

canon_rows <- function(x) {
  x <- canon_atomic(x)
  if (is.list(x)) x else as.list(x)
}

# qio's values.
canon_qio <- function(column) {
  if (is.data.frame(column)) {
    null <- is_null_struct(column)
    fields <- lapply(as.list(column), canon_qio)
    return(lapply(seq_len(nrow(column)), function(i) {
      if (null[[i]]) NULL else lapply(fields, `[[`, i)
    }))
  }
  if (
    is.list(column) &&
      !all(vapply(column, function(v) is.null(v) || is.raw(v), logical(1)))
  ) {
    return(lapply(column, function(v) {
      if (is.null(v)) {
        NULL
      } else if (is.data.frame(v)) {
        list(key = canon_atomic(v$key), value = canon_atomic(v$value))
      } else {
        canon_atomic(v)
      }
    }))
  }
  canon_rows(column)
}

# The fields a read returns, as paths: a struct's fields one by one, at every
# depth, and anything else (a flat column, a LIST, a MAP) as one. Duplicate
# names stay, in schema order, so two fields of one name are compared by
# position.
qio_fields <- function(column, path) {
  if (!is.data.frame(column)) {
    return(path)
  }
  unlist(lapply(seq_along(column), function(j) {
    qio_fields(column[[j]], paste0(path, ".", names(column)[[j]]))
  }))
}

arrow_fields <- function(type, path) {
  if (!inherits(type, "StructType")) {
    return(path)
  }
  unlist(lapply(type$fields(), function(f) {
    arrow_fields(f$type, paste0(path, ".", f$name))
  }))
}

# Whether the field at `path` holds a leaf qio said it skipped: those are
# left out of what qio returns by contract, and Arrow converts some of them
# (a list of lists) in ways this canonical form does not cover.
holds_skipped <- function(path, skipped) {
  any(skipped == path | startsWith(skipped, paste0(path, ".")))
}

# Arrow's values, from the Array itself so that struct validity is its own.
# A struct keeps the fields, by position, that hold any leaf qio did not skip.
canon_arrow <- function(array, path, skipped) {
  type <- array$type
  if (inherits(type, "StructType")) {
    null <- as.vector(arrow::call_function("is_null", array))
    fields <- type$fields()
    keep <- which(vapply(
      fields,
      function(f) {
        kept <- arrow_fields(f$type, paste0(path, ".", f$name))
        !all(vapply(kept, holds_skipped, logical(1), skipped = skipped))
      },
      logical(1)
    ))
    values <- lapply(keep, function(i) {
      canon_arrow(
        array$field(i - 1L),
        paste0(path, ".", fields[[i]]$name),
        skipped
      )
    })
    names(values) <- vapply(fields[keep], function(f) f$name, character(1))
    return(lapply(seq_len(array$length()), function(i) {
      if (null[[i]]) NULL else lapply(values, `[[`, i)
    }))
  }
  if (inherits(type, "MapType")) {
    values <- as.vector(array)
    return(lapply(values, function(v) {
      if (is.null(v)) {
        NULL
      } else {
        list(key = canon_atomic(v$key), value = canon_atomic(v$value))
      }
    }))
  }
  if (inherits(type, c("ListType", "LargeListType"))) {
    values <- as.vector(array)
    return(lapply(values, function(v) {
      if (is.null(v)) NULL else canon_atomic(v)
    }))
  }
  canon_rows(as.vector(array))
}

# The file as Arrow reads it, less what qio skipped (`skipped`, the leaf
# paths of the skip message): `fields`, the paths qio_fields() should give
# for qio's read, and `values`, the canonical columns, in order and by
# position, so a repeated top-level name is no obstacle.
canon_arrow_table <- function(path, skipped = character(0)) {
  table <- arrow::read_parquet(path, as_data_frame = FALSE)
  schema <- table$schema$fields
  fields <- character(0)
  values <- stats::setNames(list(), character(0))
  for (i in seq_along(schema)) {
    name <- schema[[i]]$name
    kept <- arrow_fields(schema[[i]]$type, name)
    kept <- kept[!vapply(kept, holds_skipped, logical(1), skipped = skipped)]
    if (!length(kept)) {
      next
    }
    fields <- c(fields, kept)
    chunked <- table$column(i - 1L)
    values[[length(values) + 1L]] <- unlist(
      lapply(chunked$chunks, canon_arrow, path = name, skipped = skipped),
      recursive = FALSE
    )
    names(values)[[length(values)]] <- name
  }
  list(fields = fields, values = values)
}

# The fixtures test-ci-nested-oracle.R compares with Arrow.
nested_oracle_files <- function() {
  c(
    file.path("parquet", nested_shapes_variants),
    file.path(
      "parquet",
      c(
        "nested_edge.parquet",
        "nested_empty.parquet",
        "nested_long.parquet",
        "nested_unsupported.parquet",
        "nested_mixed.parquet",
        "nested_maps.snappy.parquet",
        "nullable.impala.parquet",
        "name_collision.parquet",
        "duplicate_paths.parquet",
        "nested_sibling_groups.parquet",
        "nested_legacy.parquet",
        "old_list_structure.parquet",
        "repeated_no_annotation.parquet",
        "repeated_primitive_no_list.parquet",
        "map_no_value.parquet",
        "shredded_variant-case-001.parquet"
      )
    ),
    file.path("parquet", "delta", list.files(test_path("parquet", "delta")))
  )
}
