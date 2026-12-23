# a path inside a LIST or MAP is refused with the path to use

    Code
      collect(file, columns = "sm.pv.key_value")
    Condition <qio_error_nested_path>
      Error:
      ! Parquet column `sm.pv.key_value` is part of the LIST or MAP `sm.pv`; select `sm.pv` whole.

---

    Code
      collect(file, columns = c("nope", "s.z"))
    Condition <qio_error_unknown_column>
      Error:
      ! Unknown Parquet columns: `nope`, `s.z`.

# selecting an unsupported shape is an error naming it

    Code
      collect(file, columns = "ls.list.element.a")
    Condition <qio_error_nested_unsupported>
      Error:
      ! Parquet column `ls.list.element.a` cannot be read: `ls` is a list of structs, which qio does not read.

# is_null_struct() follows row subsetting and refuses a stale mask

    Code
      is_null_struct(combined$s)
    Condition <qio_error_stale_null_mask>
      Error:
      ! The null mask of this struct column no longer matches its rows; it was probably combined with rbind() after reading.

# a LIST assembled without its leaf is an internal error

    Code
      qio_build_container(l, "list", list(), layout, 8L)
    Condition <qio_error_internal>
      Error:
      ! qio: internal error: a LIST or MAP was read without its leaves.

