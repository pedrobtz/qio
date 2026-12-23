#!/usr/bin/env python3
"""Decoder fixtures for the 0.2.0 review findings (#84, #88, #91, #94).

Each family targets one decoder path in the vendored carquet library that no
other fixture reaches, and the generator checks the property that makes its
test meaningful, so a regenerated file cannot quietly lose it.

delta_widths.parquet, delta_widths-list.parquet (#84)
    DELTA_BINARY_PACKED at every mini-block bit width: an INT64 column with
    widths 1-64, each exactly once, and an INT32 column with widths 1-32, each
    four times; the list file holds the same INT64 values inside a
    list<int64>. The generator parses the written delta streams and aborts
    unless every width is present. delta_widths-expected.txt.gz holds the values
    as decimal text, one row per line, because an INT64 cannot be restated in
    R arithmetic without overflowing.

rle_level-*.parquet (#88)
    pyarrow files with one RLE run of definition or repetition levels patched
    to a value above the column's maximum that the level bit width masks back
    into range: max_def 1 (value 3), max_def 2 (value 6), max_def 3 (value 7)
    and max_rep 1 (value 2). Each must be refused.

retained_strings.parquet (#91)
    A nullable string column, zstd, one 4 MiB value and then many small pages
    in which a third of the values are null. Every page after the first holds
    fewer values than levels, which is what left carquet's retained-page
    pointer fixup walking stale entries; the large first page sizes the
    decompression buffer apart from the small retained copies, which is what
    makes UBSan see the overflow.

empty_page-v1.parquet, empty_page-v2.parquet (#94)
    A list column whose first data page holds exactly 65,536 values, qio's
    read chunk for a nested leaf, followed by an empty data page
    (num_values = 0) that pyarrow wrote into another file, copied byte for
    byte. qio's second read of the leaf therefore starts on the empty page,
    and must step over it. pyarrow reads the file back unchanged. (An empty
    page at the start of a chunk, or two in a row, would reach the same code
    from fewer bytes, but Apache Arrow reads either as the end of the chunk
    and drops the rest, so neither is a file a test can be sure of.)

Usage (pyarrow is not a qio dependency):
    uv run --no-project --with pyarrow==27.0.0 \\
        python -I tools/generate-decode-fixtures.py tests/testthat/parquet
"""

import gzip
import struct
import sys

import pyarrow as pa
import pyarrow.parquet as pq

OUT = sys.argv[1] if len(sys.argv) > 1 else "."


def path(name):
    return f"{OUT.rstrip('/')}/{name}"


def uleb(value):
    out = bytearray()
    while True:
        byte = value & 0x7F
        value >>= 7
        if value:
            out.append(byte | 0x80)
        else:
            out.append(byte)
            return bytes(out)


def read_uleb(data, pos):
    value = shift = 0
    while True:
        byte = data[pos]
        pos += 1
        value |= (byte & 0x7F) << shift
        shift += 7
        if not byte & 0x80:
            return value, pos


# --- Thrift compact protocol, enough to walk page headers --------------------


def unzigzag(z):
    return (z >> 1) ^ -(z & 1)


def skip_field(data, pos, kind):
    if kind in (1, 2):
        return pos
    if kind == 3:
        return pos + 1
    if kind in (4, 5, 6):
        return read_uleb(data, pos)[1]
    if kind == 7:
        return pos + 8
    if kind == 8:
        n, pos = read_uleb(data, pos)
        return pos + n
    if kind in (9, 10):
        head = data[pos]
        pos += 1
        n, element = head >> 4, head & 0xF
        if n == 15:
            n, pos = read_uleb(data, pos)
        for _ in range(n):
            pos = skip_field(data, pos, element)
        return pos
    if kind == 12:
        return read_struct(data, pos)[0]
    raise ValueError(f"thrift type {kind}")


def read_struct(data, pos):
    """Return (end, {field id: int or nested dict}) for the struct at pos."""
    field = 0
    fields = {}
    while True:
        head = data[pos]
        pos += 1
        if head == 0:
            return pos, fields
        delta, kind = head >> 4, head & 0xF
        if delta == 0:
            z, pos = read_uleb(data, pos)
            field = unzigzag(z)
        else:
            field += delta
        if kind in (5, 6):
            fields[field] = unzigzag(read_uleb(data, pos)[0])
        if kind == 12:
            pos, fields[field] = read_struct(data, pos)
            continue
        pos = skip_field(data, pos, kind)


def chunk_pages(file):
    """Pages of the first column chunk: (offset, header bytes, payload, type, num_values)."""
    data = open(file, "rb").read()
    meta = pq.ParquetFile(file).metadata.row_group(0).column(0)
    pos = meta.dictionary_page_offset or meta.data_page_offset
    end = pos + meta.total_compressed_size
    pages = []
    while pos < end:
        header_end, header = read_struct(data, pos)
        kind = header[1]
        payload = header[3]
        values = None
        if kind in (0, 3):
            values = header[5 if kind == 0 else 8][1]
        pages.append((pos, header_end - pos, payload, kind, values))
        pos = header_end + payload
    return pages


# --- #84: every DELTA_BINARY_PACKED bit width --------------------------------

MASK64 = (1 << 64) - 1


def scramble(n):
    """A fixed 64-bit bit pattern per position (splitmix64)."""
    z = (n * 0x9E3779B97F4A7C15) & MASK64
    z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK64
    z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK64
    return z ^ (z >> 31)


def width_deltas(bits, mini_block, widths):
    """Signed deltas whose mini-blocks need exactly `widths`, in order.

    Each mini-block holds a 0 and the largest value of its width, offset by
    -2^(bits-1), so the block's minimum delta is -2^(bits-1) and the packed
    value of every delta is its unsigned offset from that.
    """
    deltas = []
    for w, width in enumerate(widths):
        mask = (1 << width) - 1
        for j in range(mini_block):
            if j == 0:
                u = 0
            elif j == 1:
                u = mask
            else:
                u = scramble(w * mini_block + j + bits) & mask
            deltas.append(u - (1 << (bits - 1)))
    return deltas


def wrap(value, bits):
    value &= (1 << bits) - 1
    return value - (1 << bits) if value >> (bits - 1) else value


def accumulate(first, deltas, bits):
    values = [first]
    for d in deltas:
        values.append(wrap(values[-1] + d, bits))
    return values


def stream_widths(data, block, mini_blocks, count):
    """The bit width of every mini-block that carries values, in order."""
    header = uleb(block) + uleb(mini_blocks) + uleb(count)
    at = data.find(header)
    assert at >= 0 and data.find(header, at + 1) < 0, "delta header not unique"
    _, pos = read_uleb(data, at + len(header))  # first value
    mini_block = block // mini_blocks
    remaining = count - 1
    widths = []
    while remaining > 0:
        _, pos = read_uleb(data, pos)  # min delta
        block_widths = data[pos : pos + mini_blocks]
        pos += mini_blocks
        for width in block_widths:
            if remaining <= 0:
                break
            widths.append(width)
            pos += mini_block * width // 8
            remaining -= mini_block
    return widths


# Arrow writes 256-value blocks of four 64-value mini-blocks for INT64 and
# 128-value blocks of four 32-value mini-blocks for INT32.
deltas64 = width_deltas(64, 64, list(range(1, 65)))
deltas32 = width_deltas(32, 32, list(range(1, 33)) * 4)
assert len(deltas64) == len(deltas32) == 4096
# Starting at 0 would put each type's minimum, which R reads as NA (bit64's
# NA for INT64), in the second row.
values64 = accumulate(12345, deltas64, 64)
values32 = accumulate(12345, deltas32, 32)
assert -(2**63) not in values64 and -(2**31) not in values32
rows = len(values64)

flat = pa.table(
    {
        "i64": pa.array(values64, pa.int64()),
        "i32": pa.array(values32, pa.int32()),
    },
    schema=pa.schema(
        [
            pa.field("i64", pa.int64(), nullable=False),
            pa.field("i32", pa.int32(), nullable=False),
        ]
    ),
)
delta_options = dict(
    use_dictionary=False,
    compression="none",
    write_statistics=False,
    store_schema=False,
    data_page_size=1 << 20,
)
pq.write_table(
    flat,
    path("delta_widths.parquet"),
    column_encoding={"i64": "DELTA_BINARY_PACKED", "i32": "DELTA_BINARY_PACKED"},
    **delta_options,
)


def list_lengths(n):
    """Row r holds r % 6 values, except that every sixth row from 4 is null."""
    lengths = []
    placed = r = 0
    while placed < n:
        if r % 6 == 4:
            lengths.append(None)
        else:
            take = min(r % 6, n - placed)
            lengths.append(take)
            placed += take
        r += 1
    return lengths


lists = []
at = 0
for length in list_lengths(rows):
    if length is None:
        lists.append(None)
    else:
        lists.append(values64[at : at + length])
        at += length
pq.write_table(
    pa.table({"l": pa.array(lists, pa.list_(pa.int64()))}),
    path("delta_widths-list.parquet"),
    column_encoding={"l.list.element": "DELTA_BINARY_PACKED"},
    data_page_version="2.0",
    **delta_options,
)

# gzip with a fixed timestamp and no name, so a rerun writes the same bytes.
text = "i64 i32\n" + "".join(f"{a} {b}\n" for a, b in zip(values64, values32))
with open(path("delta_widths-expected.txt.gz"), "wb") as raw:
    with gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0) as out:
        out.write(text.encode())

flat_bytes = open(path("delta_widths.parquet"), "rb").read()
list_bytes = open(path("delta_widths-list.parquet"), "rb").read()
assert stream_widths(flat_bytes, 256, 4, rows) == list(range(1, 65))
assert stream_widths(list_bytes, 256, 4, rows) == list(range(1, 65))
assert stream_widths(flat_bytes, 128, 4, rows) == list(range(1, 33)) * 4
assert pq.read_table(path("delta_widths.parquet")).equals(flat)
print("delta_widths: INT64 widths 1-64, INT32 widths 1-32, flat and in a list")

# --- #88: a level run value above the maximum --------------------------------


def write_base(name, table):
    file = path(name)
    pq.write_table(
        table,
        file,
        compression="none",
        use_dictionary=False,
        write_statistics=False,
        data_page_version="1.0",
        store_schema=False,
    )
    return bytearray(open(file, "rb").read())


def patch_run(data, run, occurrence, new_value):
    """Set the value byte of the `occurrence`-th match of a level section.

    `run` is a V1 level section: a 4-byte length, then one RLE run of 100
    values (header C8 01) and its 1-byte value.
    """
    at = -1
    for _ in range(occurrence + 1):
        at = data.find(run, at + 1)
        assert at >= 0, "level run not found"
    data[at + len(run) - 1] = new_value
    return data


def level_run(value):
    return bytes([3, 0, 0, 0, 0xC8, 0x01, value])


N = 100
flat_optional = pa.table({"x": pa.array([7] * N, pa.int32())})
struct_type = pa.struct([pa.field("a", pa.int32()), pa.field("b", pa.int32())])
struct_table = pa.table({"s": pa.array([{"a": 7, "b": 8}] * N, struct_type)})
list_table = pa.table({"l": pa.array([[7]] * N, pa.list_(pa.int32()))})

cases = {
    # max_def 1, bit width 1: 3 masks to 1.
    "rle_level-def1.parquet": (flat_optional, level_run(1), 0, 0x03),
    # max_def 2 (optional struct, optional field), bit width 2: 6 masks to 2.
    "rle_level-def2.parquet": (struct_table, level_run(2), 0, 0x06),
    # max_def 3 (optional list, optional element), bit width 2: 7 masks to 3.
    "rle_level-def3.parquet": (list_table, level_run(3), 0, 0x07),
    # max_rep 1, bit width 1: 2 masks to 0, a valid start of every row.
    "rle_level-rep1.parquet": (list_table, level_run(0), 0, 0x02),
}
for name, (table, run, occurrence, value) in cases.items():
    data = write_base(name, table)
    data = patch_run(data, run, occurrence, value)
    open(path(name), "wb").write(data)
    # pyarrow 27 reads a flat max_def 1 column as all present whatever the
    # run value says, so only the nested cases are checked here; the R arrow
    # package refuses all four (SOURCE.md).
    try:
        pq.read_table(path(name))
    except OSError as error:
        print(name, "refused by pyarrow:", str(error).splitlines()[0][:60])
    else:
        assert name == "rle_level-def1.parquet", f"pyarrow read {name}"
        print(name, "read by pyarrow")

# --- #91: fewer values than levels on retained pages -------------------------

retained = ["a" * (1 << 22)] + [
    None if i % 3 == 0 else f"v{i}" for i in range(300)
]
pq.write_table(
    pa.table({"x": pa.array(retained, pa.string())}),
    path("retained_strings.parquet"),
    use_dictionary=False,
    compression="zstd",
    data_page_version="1.0",
    data_page_size=100,
    write_batch_size=10,
    write_statistics=False,
    store_schema=False,
)
retained_pages = [
    p for p in chunk_pages(path("retained_strings.parquet")) if p[3] == 0
]
assert len(retained_pages) > 10, "retained_strings has too few pages"
print("retained_strings:", len(retained_pages), "data pages")

# --- #94: an empty data page where a read starts ----------------------------

# qio reads a nested leaf 65,536 values at a time (QIO_LEAF_CHUNK in
# qio_file.c). The host chunk's first data page holds exactly that many, so
# qio's second read starts on the empty page that follows it.
LEAF_CHUNK = 65536
empty_host_rows = [[i % 2 for i in range(LEAF_CHUNK)], [1, 2], None, [3], [], [4, 5, 6]]
# The donor is where pyarrow itself writes an empty page: when one batch both
# fills a page and overflows the dictionary, the fallback flushes the page it
# has just started.
empty_donor_rows = [[1, 2, 3], None, [], [None], [4, None, 5], None, [6], list(range(100))]


def write_list(file, rows, version, **options):
    pq.write_table(
        pa.table({"l": pa.array(rows, pa.list_(pa.int32()))}),
        file,
        compression="zstd",
        data_page_size=64,
        data_page_version=version,
        write_statistics=False,
        store_schema=False,
        **options,
    )


def add_empty_page(name, version):
    file = path(name)
    donor = path("empty-donor.parquet")
    write_list(donor, empty_donor_rows, version, write_batch_size=2,
               dictionary_pagesize_limit=64)
    empty = [p for p in chunk_pages(donor) if p[4] == 0]
    assert len(empty) == 1, f"pyarrow wrote {len(empty)} empty pages, not 1"
    offset, header, payload, _, _ = empty[0]
    page = open(donor, "rb").read()[offset : offset + header + payload]
    __import__("os").remove(donor)

    write_list(file, empty_host_rows, version, write_batch_size=1,
               dictionary_pagesize_limit=4)
    data = bytearray(open(file, "rb").read())
    pages = [p for p in chunk_pages(file) if p[3] in (0, 3)]
    assert [p[4] for p in pages][0] == LEAF_CHUNK, pages
    footer_length = struct.unpack("<i", data[-8:-4])[0]
    body = data[: len(data) - 8 - footer_length]
    footer = data[len(data) - 8 - footer_length : len(data) - 8]
    # After the first data page; every offset in the footer is before it.
    end = pages[0][0] + pages[0][1] + pages[0][2]
    body[end:end] = page
    meta = pq.ParquetFile(file).metadata.row_group(0)
    sizes = {
        meta.column(0).total_compressed_size,
        meta.column(0).total_uncompressed_size,
        meta.total_byte_size,
    }
    for size in sorted(sizes):
        old, new = uleb(size << 1), uleb((size + len(page)) << 1)
        assert len(old) == len(new) and footer.count(old) >= 1, size
        footer = footer.replace(old, new)
    open(file, "wb").write(
        bytes(body) + bytes(footer) + struct.pack("<i", footer_length) + b"PAR1"
    )
    counts = [p[4] for p in chunk_pages(file) if p[3] in (0, 3)]
    assert counts == [LEAF_CHUNK, 0] + counts[2:] and 0 not in counts[2:], counts
    assert pq.read_table(file).column("l").to_pylist() == empty_host_rows, name
    print(name, "data page value counts:", counts)


add_empty_page("empty_page-v1.parquet", "1.0")
add_empty_page("empty_page-v2.parquet", "2.0")
print("written with pyarrow", pa.__version__)
